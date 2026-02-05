const ethers = require("ethers");
const solc = require("solc");
const fs = require("fs");
const path = require("path");

async function main() {
    // Read the contract source
    const contractPath = path.join(__dirname, "AgentWill.sol");
    const source = fs.readFileSync(contractPath, "utf8");
    
    // Solc input
    const input = {
        language: "Solidity",
        sources: {
            "AgentWill.sol": { content: source }
        },
        settings: {
            optimizer: { enabled: true, runs: 200 },
            outputSelection: {
                "*": { "*": ["abi", "evm.bytecode.object"] }
            }
        }
    };
    
    // Import callback for OpenZeppelin
    function findImports(importPath) {
        try {
            let fullPath;
            if (importPath.startsWith("@openzeppelin/")) {
                fullPath = path.join(__dirname, "node_modules", importPath);
            } else {
                fullPath = path.join(__dirname, importPath);
            }
            return { contents: fs.readFileSync(fullPath, "utf8") };
        } catch (e) {
            return { error: `File not found: ${importPath}` };
        }
    }
    
    console.log("Compiling AgentWill.sol...");
    const output = JSON.parse(solc.compile(JSON.stringify(input), { import: findImports }));
    
    if (output.errors) {
        output.errors.forEach(err => {
            if (err.severity === "error") {
                console.error(err.formattedMessage);
                process.exit(1);
            } else {
                console.warn(err.formattedMessage);
            }
        });
    }
    
    const contract = output.contracts["AgentWill.sol"]["AgentWill"];
    const abi = contract.abi;
    const bytecode = "0x" + contract.evm.bytecode.object;
    
    console.log("Contract compiled successfully!");
    
    // Connect to Base Sepolia (ethers v5)
    const provider = new ethers.providers.JsonRpcProvider("https://sepolia.base.org");
    const privateKey = process.env.PRIVATE_KEY;
    
    if (!privateKey) {
        console.error("PRIVATE_KEY environment variable not set");
        process.exit(1);
    }
    
    const wallet = new ethers.Wallet(privateKey, provider);
    console.log(`Deploying from: ${wallet.address}`);
    
    // Check balance
    const balance = await provider.getBalance(wallet.address);
    console.log(`Balance: ${ethers.utils.formatEther(balance)} ETH`);
    
    if (balance.isZero()) {
        console.error("No ETH balance! Get testnet ETH first.");
        process.exit(1);
    }
    
    // Deploy
    console.log("Deploying contract...");
    const factory = new ethers.ContractFactory(abi, bytecode, wallet);
    const deployTx = await factory.deploy();
    
    console.log(`Transaction hash: ${deployTx.deployTransaction.hash}`);
    console.log("Waiting for confirmation...");
    
    await deployTx.deployed();
    const address = deployTx.address;
    
    console.log(`\n✅ AgentWill deployed to: ${address}`);
    console.log(`View on BaseScan: https://sepolia.basescan.org/address/${address}`);
    
    // Save deployment info
    const deploymentInfo = {
        address,
        network: "Base Sepolia",
        chainId: 84532,
        deployer: wallet.address,
        txHash: deployTx.deployTransaction.hash,
        timestamp: new Date().toISOString(),
        abi
    };
    
    fs.writeFileSync(
        path.join(__dirname, "deployment.json"),
        JSON.stringify(deploymentInfo, null, 2)
    );
    console.log("\nDeployment info saved to deployment.json");
}

main().catch(console.error);
