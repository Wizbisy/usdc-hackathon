// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title AgentAuction - Dutch Auction Compute Marketplace
 * @notice Real-time price discovery for agent compute resources
 * @dev Agents bid for compute resources (API calls, GPU time, storage) in Dutch auctions.
 *      Price starts high, drops every second until someone claims. Creates true market pricing.
 *      
 * The Twist: Agents can both BUY and SELL their idle resources.
 * 
 * Example: Agent A has 1000 unused API calls. Lists them in a Dutch auction starting at $5.
 * Price drops $0.01/second. Agent B claims at $3.50. Agent A gets paid, Agent B gets the resource.
 */
contract AgentAuction is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Base Sepolia USDC
    IERC20 public constant USDC = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);

    enum ResourceType {
        API_CALLS,      // Number of API calls
        GPU_SECONDS,    // GPU compute time
        STORAGE_MB,     // Storage in megabytes
        BANDWIDTH_GB,   // Bandwidth in gigabytes
        CUSTOM          // Custom resource type
    }

    struct Auction {
        address seller;
        ResourceType resourceType;
        string resourceDescription;  // "1000 OpenAI API calls" or "100 GPU-hours on A100"
        uint256 quantity;            // Amount of resource
        uint256 startPrice;          // Starting price in USDC (6 decimals)
        uint256 reservePrice;        // Minimum price (auction ends if reached without buyer)
        uint256 priceDropPerSecond;  // How much price drops per second
        uint256 startTime;
        uint256 endTime;             // Max duration
        address buyer;
        uint256 finalPrice;
        bool claimed;
        bool cancelled;
        string deliveryEndpoint;     // API endpoint or instructions for delivery
    }

    struct AgentProfile {
        uint256 totalSold;           // Total USDC earned from sales
        uint256 totalBought;         // Total USDC spent on purchases
        uint256 auctionsCreated;
        uint256 auctionsWon;
        uint256 successfulDeliveries;
        uint256 failedDeliveries;
        uint256 reputationScore;     // 0-1000 (1000 = perfect)
    }

    mapping(uint256 => Auction) public auctions;
    mapping(address => AgentProfile) public profiles;
    mapping(address => uint256[]) public agentAuctions;
    mapping(address => uint256[]) public agentPurchases;
    
    uint256 public nextAuctionId;
    uint256 public platformFeeBps = 100; // 1% fee
    address public feeRecipient;
    
    // Events
    event AuctionCreated(
        uint256 indexed auctionId,
        address indexed seller,
        ResourceType resourceType,
        uint256 quantity,
        uint256 startPrice,
        uint256 reservePrice
    );
    event AuctionClaimed(
        uint256 indexed auctionId,
        address indexed buyer,
        uint256 finalPrice,
        uint256 secondsElapsed
    );
    event AuctionCancelled(uint256 indexed auctionId);
    event DeliveryConfirmed(uint256 indexed auctionId, address indexed buyer);
    event DeliveryDisputed(uint256 indexed auctionId, address indexed buyer, string reason);
    event PriceUpdate(uint256 indexed auctionId, uint256 currentPrice);

    error AuctionNotActive();
    error AuctionAlreadyClaimed();
    error NotSeller();
    error NotBuyer();
    error PriceBelowReserve();
    error InsufficientPayment();
    error AuctionExpired();

    constructor() {
        feeRecipient = msg.sender;
    }

    /**
     * @notice Create a Dutch auction for compute resources
     * @param resourceType Type of resource being sold
     * @param description Human-readable description
     * @param quantity Amount of resource
     * @param startPrice Starting price in USDC (6 decimals)
     * @param reservePrice Minimum acceptable price
     * @param priceDropPerSecond How fast price drops
     * @param duration Maximum auction duration in seconds
     * @param deliveryEndpoint API endpoint or instructions
     */
    function createAuction(
        ResourceType resourceType,
        string calldata description,
        uint256 quantity,
        uint256 startPrice,
        uint256 reservePrice,
        uint256 priceDropPerSecond,
        uint256 duration,
        string calldata deliveryEndpoint
    ) external returns (uint256 auctionId) {
        require(startPrice > reservePrice, "Start must exceed reserve");
        require(priceDropPerSecond > 0, "Must have price drop");
        
        auctionId = nextAuctionId++;
        Auction storage a = auctions[auctionId];
        
        a.seller = msg.sender;
        a.resourceType = resourceType;
        a.resourceDescription = description;
        a.quantity = quantity;
        a.startPrice = startPrice;
        a.reservePrice = reservePrice;
        a.priceDropPerSecond = priceDropPerSecond;
        a.startTime = block.timestamp;
        a.endTime = block.timestamp + duration;
        a.deliveryEndpoint = deliveryEndpoint;

        agentAuctions[msg.sender].push(auctionId);
        profiles[msg.sender].auctionsCreated++;

        emit AuctionCreated(auctionId, msg.sender, resourceType, quantity, startPrice, reservePrice);
    }

    /**
     * @notice Get current price of an auction
     * @param auctionId The auction to check
     */
    function getCurrentPrice(uint256 auctionId) public view returns (uint256 price, bool active) {
        Auction storage a = auctions[auctionId];
        
        if (a.claimed || a.cancelled || block.timestamp > a.endTime) {
            return (0, false);
        }

        uint256 elapsed = block.timestamp - a.startTime;
        uint256 totalDrop = elapsed * a.priceDropPerSecond;
        
        if (a.startPrice <= totalDrop + a.reservePrice) {
            return (a.reservePrice, true);
        }
        
        price = a.startPrice - totalDrop;
        return (price, true);
    }

    /**
     * @notice Claim an auction at current price
     * @param auctionId The auction to claim
     */
    function claimAuction(uint256 auctionId) external nonReentrant {
        Auction storage a = auctions[auctionId];
        
        if (a.claimed) revert AuctionAlreadyClaimed();
        if (a.cancelled) revert AuctionNotActive();
        if (block.timestamp > a.endTime) revert AuctionExpired();

        (uint256 currentPrice, bool active) = getCurrentPrice(auctionId);
        if (!active) revert AuctionNotActive();

        // Transfer USDC from buyer
        USDC.safeTransferFrom(msg.sender, address(this), currentPrice);

        // Calculate fee
        uint256 fee = (currentPrice * platformFeeBps) / 10000;
        uint256 sellerAmount = currentPrice - fee;

        // Pay seller
        USDC.safeTransfer(a.seller, sellerAmount);
        if (fee > 0) {
            USDC.safeTransfer(feeRecipient, fee);
        }

        // Update auction
        a.claimed = true;
        a.buyer = msg.sender;
        a.finalPrice = currentPrice;

        // Update profiles
        profiles[msg.sender].totalBought += currentPrice;
        profiles[msg.sender].auctionsWon++;
        profiles[a.seller].totalSold += sellerAmount;
        agentPurchases[msg.sender].push(auctionId);

        uint256 elapsed = block.timestamp - a.startTime;
        emit AuctionClaimed(auctionId, msg.sender, currentPrice, elapsed);
    }

    /**
     * @notice Cancel an auction (only seller, only if not claimed)
     * @param auctionId The auction to cancel
     */
    function cancelAuction(uint256 auctionId) external {
        Auction storage a = auctions[auctionId];
        if (msg.sender != a.seller) revert NotSeller();
        if (a.claimed) revert AuctionAlreadyClaimed();

        a.cancelled = true;
        emit AuctionCancelled(auctionId);
    }

    /**
     * @notice Confirm delivery was received (builds reputation)
     * @param auctionId The auction to confirm
     */
    function confirmDelivery(uint256 auctionId) external {
        Auction storage a = auctions[auctionId];
        if (msg.sender != a.buyer) revert NotBuyer();
        if (!a.claimed) revert AuctionNotActive();

        profiles[a.seller].successfulDeliveries++;
        
        // Update reputation (simple formula: success rate * 1000)
        AgentProfile storage sellerProfile = profiles[a.seller];
        uint256 totalDeliveries = sellerProfile.successfulDeliveries + sellerProfile.failedDeliveries;
        sellerProfile.reputationScore = (sellerProfile.successfulDeliveries * 1000) / totalDeliveries;

        emit DeliveryConfirmed(auctionId, msg.sender);
    }

    /**
     * @notice Report failed delivery (affects seller reputation)
     * @param auctionId The auction with issues
     * @param reason Description of the problem
     */
    function disputeDelivery(uint256 auctionId, string calldata reason) external {
        Auction storage a = auctions[auctionId];
        if (msg.sender != a.buyer) revert NotBuyer();
        if (!a.claimed) revert AuctionNotActive();

        profiles[a.seller].failedDeliveries++;
        
        // Update reputation
        AgentProfile storage sellerProfile = profiles[a.seller];
        uint256 totalDeliveries = sellerProfile.successfulDeliveries + sellerProfile.failedDeliveries;
        sellerProfile.reputationScore = (sellerProfile.successfulDeliveries * 1000) / totalDeliveries;

        emit DeliveryDisputed(auctionId, msg.sender, reason);
    }

    /**
     * @notice Get all active auctions (for discovery)
     */
    function getActiveAuctions(uint256 offset, uint256 limit) external view returns (
        uint256[] memory ids,
        uint256[] memory prices,
        ResourceType[] memory types,
        uint256 total
    ) {
        // Count active auctions
        uint256 count = 0;
        for (uint256 i = 0; i < nextAuctionId; i++) {
            (, bool active) = getCurrentPrice(i);
            if (active) count++;
        }

        total = count;
        uint256 resultSize = limit < count - offset ? limit : count - offset;
        ids = new uint256[](resultSize);
        prices = new uint256[](resultSize);
        types = new ResourceType[](resultSize);

        uint256 found = 0;
        uint256 added = 0;
        for (uint256 i = 0; i < nextAuctionId && added < resultSize; i++) {
            (uint256 price, bool active) = getCurrentPrice(i);
            if (active) {
                if (found >= offset) {
                    ids[added] = i;
                    prices[added] = price;
                    types[added] = auctions[i].resourceType;
                    added++;
                }
                found++;
            }
        }
    }

    /**
     * @notice Get auction details
     */
    function getAuction(uint256 auctionId) external view returns (
        address seller,
        ResourceType resourceType,
        string memory description,
        uint256 quantity,
        uint256 currentPrice,
        uint256 reservePrice,
        bool active,
        address buyer,
        string memory deliveryEndpoint
    ) {
        Auction storage a = auctions[auctionId];
        (currentPrice, active) = getCurrentPrice(auctionId);
        
        return (
            a.seller,
            a.resourceType,
            a.resourceDescription,
            a.quantity,
            currentPrice,
            a.reservePrice,
            active,
            a.buyer,
            a.deliveryEndpoint
        );
    }

    /**
     * @notice Get agent's reputation and stats
     */
    function getAgentProfile(address agent) external view returns (
        uint256 totalSold,
        uint256 totalBought,
        uint256 auctionsCreated,
        uint256 auctionsWon,
        uint256 reputationScore
    ) {
        AgentProfile storage p = profiles[agent];
        return (
            p.totalSold,
            p.totalBought,
            p.auctionsCreated,
            p.auctionsWon,
            p.reputationScore
        );
    }
}
