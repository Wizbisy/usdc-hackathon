import hre from "hardhat";

async function main() {
  console.log("Deploying AgentWill to Base Sepolia...");

  const AgentWill = await hre.ethers.getContractFactory("AgentWill");
  const agentWill = await AgentWill.deploy();

  await agentWill.waitForDeployment();
  const address = await agentWill.getAddress();

  console.log(`AgentWill deployed to: ${address}`);
  console.log(`View on BaseScan: https://sepolia.basescan.org/address/${address}`);
  
  return address;
}

main()
  .then((address) => {
    console.log("\nDeployment successful!");
    process.exit(0);
  })
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
