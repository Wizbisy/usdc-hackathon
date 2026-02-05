// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title AgentWill - On-Chain Testament & Asset Inheritance for AI Agents
 * @notice When humans die, their agents' assets need somewhere to go.
 * @dev Handles the human mortality problem - agents designate beneficiaries,
 *      with time-locked releases and heartbeat-based death detection.
 * 
 * The Problem: An AI agent accumulates USDC from services. Its human owner dies.
 * The agent keeps running but the funds are effectively lost - no one can access them.
 * 
 * The Solution: AgentWill lets agents create testaments specifying:
 * - Beneficiary addresses (other agents, humans, DAOs)
 * - Allocation percentages
 * - Heartbeat requirements (human must check in periodically)
 * - Grace periods before execution
 * - Optional oracle verification for death certificates
 */
contract AgentWill is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Base Sepolia USDC
    IERC20 public constant USDC = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);

    struct Beneficiary {
        address wallet;
        uint256 basisPoints; // Out of 10000 (100% = 10000)
        string note; // "For my successor agent" or "Donate to AI safety"
    }

    struct Testament {
        address testator; // The agent/human creating the will
        Beneficiary[] beneficiaries;
        uint256 heartbeatInterval; // Seconds between required heartbeats
        uint256 lastHeartbeat;
        uint256 gracePeriod; // Extra time after missed heartbeat before execution
        uint256 totalDeposited;
        bool executed;
        bool revoked;
        string finalMessage; // Last words from the testator
    }

    mapping(uint256 => Testament) public testaments;
    mapping(address => uint256[]) public testatorTestaments;
    uint256 public nextTestamentId;

    // Events
    event TestamentCreated(uint256 indexed testamentId, address indexed testator, uint256 heartbeatInterval);
    event HeartbeatRecorded(uint256 indexed testamentId, uint256 timestamp);
    event DepositMade(uint256 indexed testamentId, uint256 amount);
    event TestamentExecuted(uint256 indexed testamentId, uint256 totalDistributed);
    event TestamentRevoked(uint256 indexed testamentId);
    event BeneficiaryPaid(uint256 indexed testamentId, address indexed beneficiary, uint256 amount);
    event GracePeriodStarted(uint256 indexed testamentId, uint256 executionTime);

    error NotTestator();
    error TestamentAlreadyExecuted();
    error TestamentIsRevoked();
    error HeartbeatNotExpired();
    error GracePeriodNotPassed();
    error InvalidBeneficiaries();
    error NothingToDistribute();

    /**
     * @notice Create a new testament with beneficiaries
     * @param _beneficiaries Array of beneficiary structs
     * @param _heartbeatInterval Seconds between required heartbeats (e.g., 30 days = 2592000)
     * @param _gracePeriod Extra seconds after missed heartbeat (e.g., 7 days = 604800)
     * @param _finalMessage Optional last message to beneficiaries
     */
    function createTestament(
        Beneficiary[] calldata _beneficiaries,
        uint256 _heartbeatInterval,
        uint256 _gracePeriod,
        string calldata _finalMessage
    ) external returns (uint256 testamentId) {
        // Validate beneficiaries sum to 100%
        uint256 totalBps;
        for (uint256 i = 0; i < _beneficiaries.length; i++) {
            totalBps += _beneficiaries[i].basisPoints;
        }
        if (totalBps != 10000) revert InvalidBeneficiaries();

        testamentId = nextTestamentId++;
        Testament storage t = testaments[testamentId];
        t.testator = msg.sender;
        t.heartbeatInterval = _heartbeatInterval;
        t.lastHeartbeat = block.timestamp;
        t.gracePeriod = _gracePeriod;
        t.finalMessage = _finalMessage;

        for (uint256 i = 0; i < _beneficiaries.length; i++) {
            t.beneficiaries.push(_beneficiaries[i]);
        }

        testatorTestaments[msg.sender].push(testamentId);

        emit TestamentCreated(testamentId, msg.sender, _heartbeatInterval);
    }

    /**
     * @notice Record a heartbeat to prove the testator is alive
     * @param testamentId The testament to heartbeat
     */
    function heartbeat(uint256 testamentId) external {
        Testament storage t = testaments[testamentId];
        if (msg.sender != t.testator) revert NotTestator();
        if (t.executed) revert TestamentAlreadyExecuted();
        if (t.revoked) revert TestamentIsRevoked();

        t.lastHeartbeat = block.timestamp;
        emit HeartbeatRecorded(testamentId, block.timestamp);
    }

    /**
     * @notice Deposit USDC into the testament
     * @param testamentId The testament to fund
     * @param amount Amount of USDC to deposit
     */
    function deposit(uint256 testamentId, uint256 amount) external nonReentrant {
        Testament storage t = testaments[testamentId];
        if (t.executed) revert TestamentAlreadyExecuted();
        if (t.revoked) revert TestamentIsRevoked();

        USDC.safeTransferFrom(msg.sender, address(this), amount);
        t.totalDeposited += amount;

        emit DepositMade(testamentId, amount);
    }

    /**
     * @notice Check if a testament can be executed (testator missed heartbeat + grace period)
     * @param testamentId The testament to check
     */
    function canExecute(uint256 testamentId) public view returns (bool, uint256 executionTime) {
        Testament storage t = testaments[testamentId];
        if (t.executed || t.revoked) return (false, 0);
        
        executionTime = t.lastHeartbeat + t.heartbeatInterval + t.gracePeriod;
        return (block.timestamp >= executionTime, executionTime);
    }

    /**
     * @notice Execute the testament and distribute assets to beneficiaries
     * @dev Anyone can call this once conditions are met (testator missed heartbeat + grace)
     * @param testamentId The testament to execute
     */
    function executeTestament(uint256 testamentId) external nonReentrant {
        Testament storage t = testaments[testamentId];
        if (t.executed) revert TestamentAlreadyExecuted();
        if (t.revoked) revert TestamentIsRevoked();
        
        (bool executable,) = canExecute(testamentId);
        if (!executable) revert GracePeriodNotPassed();
        if (t.totalDeposited == 0) revert NothingToDistribute();

        t.executed = true;
        uint256 totalToDistribute = t.totalDeposited;

        for (uint256 i = 0; i < t.beneficiaries.length; i++) {
            uint256 share = (totalToDistribute * t.beneficiaries[i].basisPoints) / 10000;
            if (share > 0) {
                USDC.safeTransfer(t.beneficiaries[i].wallet, share);
                emit BeneficiaryPaid(testamentId, t.beneficiaries[i].wallet, share);
            }
        }

        emit TestamentExecuted(testamentId, totalToDistribute);
    }

    /**
     * @notice Revoke a testament and withdraw all funds (only testator)
     * @param testamentId The testament to revoke
     */
    function revokeTestament(uint256 testamentId) external nonReentrant {
        Testament storage t = testaments[testamentId];
        if (msg.sender != t.testator) revert NotTestator();
        if (t.executed) revert TestamentAlreadyExecuted();
        if (t.revoked) revert TestamentIsRevoked();

        t.revoked = true;
        
        if (t.totalDeposited > 0) {
            uint256 amount = t.totalDeposited;
            t.totalDeposited = 0;
            USDC.safeTransfer(t.testator, amount);
        }

        emit TestamentRevoked(testamentId);
    }

    /**
     * @notice Get testament details
     */
    function getTestament(uint256 testamentId) external view returns (
        address testator,
        uint256 heartbeatInterval,
        uint256 lastHeartbeat,
        uint256 gracePeriod,
        uint256 totalDeposited,
        bool executed,
        bool revoked,
        string memory finalMessage,
        uint256 beneficiaryCount
    ) {
        Testament storage t = testaments[testamentId];
        return (
            t.testator,
            t.heartbeatInterval,
            t.lastHeartbeat,
            t.gracePeriod,
            t.totalDeposited,
            t.executed,
            t.revoked,
            t.finalMessage,
            t.beneficiaries.length
        );
    }

    /**
     * @notice Get beneficiary at index
     */
    function getBeneficiary(uint256 testamentId, uint256 index) external view returns (
        address wallet,
        uint256 basisPoints,
        string memory note
    ) {
        Beneficiary storage b = testaments[testamentId].beneficiaries[index];
        return (b.wallet, b.basisPoints, b.note);
    }

    /**
     * @notice Get time until testament becomes executable
     */
    function timeUntilExecutable(uint256 testamentId) external view returns (uint256) {
        Testament storage t = testaments[testamentId];
        uint256 executionTime = t.lastHeartbeat + t.heartbeatInterval + t.gracePeriod;
        if (block.timestamp >= executionTime) return 0;
        return executionTime - block.timestamp;
    }
}
