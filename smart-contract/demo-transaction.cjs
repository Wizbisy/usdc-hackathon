const ethers = require("ethers");
const fs = require("fs");
const path = require("path");

async function main() {
    // Load deployment info
    const deployment = JSON.parse(fs.readFileSync(path.join(__dirname, "deployment.json"), "utf8"));
    
    // Connect to Base Sepolia
    const provider = new ethers.providers.JsonRpcProvider("https://sepolia.base.org");
    const privateKey = process.env.PRIVATE_KEY;
    const wallet = new ethers.Wallet(privateKey, provider);
    
    console.log(`Using wallet: ${wallet.address}`);
    
    // Create contract instance
    const contract = new ethers.Contract(deployment.address, deployment.abi, wallet);
    
    console.log("\n📜 Creating a demo testament...");
    
    // Create a testament with:
    // - 1 beneficiary (a demo address) getting 100%
    // - 7 day heartbeat interval (604800 seconds)
    // - 3 day grace period (259200 seconds)
    // - A meaningful final message
    
    const beneficiaries = [
        {
            wallet: "0x000000000000000000000000000000000000dEaD", // burn address as demo beneficiary
            basisPoints: 10000, // 100%
            note: "Demo beneficiary - In production, this would be a successor agent or charity"
        }
    ];
    
    const heartbeatInterval = 604800; // 7 days in seconds
    const gracePeriod = 259200; // 3 days in seconds
    const finalMessage = "This is Wizbisy's testament. If you're reading this, the heartbeat was missed. The assets go to the designated beneficiary. - Created for USDC Hackathon 2026";
    
    console.log("Parameters:");
    console.log(`  Beneficiary: ${beneficiaries[0].wallet} (100%)`);
    console.log(`  Heartbeat Interval: ${heartbeatInterval} seconds (7 days)`);
    console.log(`  Grace Period: ${gracePeriod} seconds (3 days)`);
    console.log(`  Final Message: "${finalMessage.substring(0, 50)}..."`);
    
    const tx = await contract.createTestament(
        beneficiaries,
        heartbeatInterval,
        gracePeriod,
        finalMessage
    );
    
    console.log(`\nTransaction submitted: ${tx.hash}`);
    console.log("Waiting for confirmation...");
    
    const receipt = await tx.wait();
    console.log(`\n✅ Testament created!`);
    console.log(`Block: ${receipt.blockNumber}`);
    console.log(`Gas used: ${receipt.gasUsed.toString()}`);
    
    // Parse event to get testament ID
    const event = receipt.events.find(e => e.event === "TestamentCreated");
    if (event) {
        console.log(`Testament ID: ${event.args.testamentId.toString()}`);
    }
    
    console.log(`\nView TX: https://sepolia.basescan.org/tx/${tx.hash}`);
    
    // Save demo transaction info
    const demoInfo = {
        testamentId: event ? event.args.testamentId.toString() : "0",
        txHash: tx.hash,
        blockNumber: receipt.blockNumber,
        timestamp: new Date().toISOString()
    };
    
    fs.writeFileSync(
        path.join(__dirname, "demo-tx.json"),
        JSON.stringify(demoInfo, null, 2)
    );
    console.log("\nDemo transaction info saved to demo-tx.json");
}

main().catch(console.error);
