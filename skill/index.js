const Jimp = require('jimp');
const crypto = require('crypto');
const zlib = require('zlib');
const { ethers } = require('ethers');

const MAGIC_HEADER = 'WHISPER_V1';
const USDC_ABI = ['function transfer(address to, uint256 amount) returns (bool)'];

class USDCWhisper {
  constructor(config = {}) {
    this.config = {
      chain: 'base-sepolia',
      chainId: 84532,
      rpc: 'https://sepolia.base.org',
      usdc: '0x036CbD53842c5426634e7929541eC2318f3dCF7e',
      ...config
    };
  }

  /**
   * Embed a USDC payment request into an image
   */
  async embed({ inputImage, payment, outputPath, encryptionKey }) {
    // Load image
    const image = await Jimp.read(inputImage);
    
    // Prepare payload
    const payload = {
      v: 1,
      type: 'usdc_payment',
      chain: this.config.chain,
      recipient: payment.recipient,
      amount: payment.amount,
      memo: payment.memo || '',
      expiry: payment.expiry || Math.floor(Date.now() / 1000) + 86400 * 7, // 7 days
      nonce: crypto.randomBytes(8).toString('hex'),
      created: Math.floor(Date.now() / 1000)
    };

    // Sign if wallet provided
    if (payment.wallet) {
      const message = JSON.stringify({
        recipient: payload.recipient,
        amount: payload.amount,
        memo: payload.memo,
        expiry: payload.expiry,
        nonce: payload.nonce
      });
      payload.sig = await payment.wallet.signMessage(message);
      payload.signer = await payment.wallet.getAddress();
    }

    // Compress
    let data = zlib.deflateSync(JSON.stringify(payload));
    
    // Encrypt if key provided
    if (encryptionKey) {
      const key = crypto.scryptSync(encryptionKey, 'usdc-whisper-salt', 32);
      const iv = crypto.randomBytes(16);
      const cipher = crypto.createCipheriv('aes-256-cbc', key, iv);
      data = Buffer.concat([iv, cipher.update(data), cipher.final()]);
    }

    // Add magic header and length
    const header = Buffer.from(MAGIC_HEADER);
    const length = Buffer.alloc(4);
    length.writeUInt32LE(data.length);
    const fullPayload = Buffer.concat([header, length, data]);

    // Check capacity
    const capacity = Math.floor((image.bitmap.width * image.bitmap.height * 3) / 8);
    if (fullPayload.length > capacity) {
      throw new Error(`Payload too large. Need ${fullPayload.length} bytes, have ${capacity}`);
    }

    // Embed using LSB
    let bitIndex = 0;
    const bits = this._bytesToBits(fullPayload);

    image.scan(0, 0, image.bitmap.width, image.bitmap.height, (x, y, idx) => {
      // Modify R, G, B channels (skip Alpha)
      for (let c = 0; c < 3; c++) {
        if (bitIndex < bits.length) {
          const bit = bits[bitIndex++];
          image.bitmap.data[idx + c] = (image.bitmap.data[idx + c] & 0xFE) | bit;
        }
      }
    });

    // Save output
    await image.writeAsync(outputPath);
    return outputPath;
  }

  /**
   * Extract a USDC payment request from an image
   */
  async extract({ imagePath, encryptionKey }) {
    // Load image
    const image = await Jimp.read(imagePath);
    
    // Extract all LSBs
    const bits = [];
    image.scan(0, 0, image.bitmap.width, image.bitmap.height, (x, y, idx) => {
      for (let c = 0; c < 3; c++) {
        bits.push(image.bitmap.data[idx + c] & 1);
      }
    });

    // Convert to bytes
    const bytes = this._bitsToBytes(bits);
    
    // Check magic header
    const header = bytes.slice(0, MAGIC_HEADER.length).toString();
    if (header !== MAGIC_HEADER) {
      return null; // No payment embedded
    }

    // Read length
    const length = bytes.readUInt32LE(MAGIC_HEADER.length);
    let data = bytes.slice(MAGIC_HEADER.length + 4, MAGIC_HEADER.length + 4 + length);

    // Decrypt if key provided
    if (encryptionKey) {
      const key = crypto.scryptSync(encryptionKey, 'usdc-whisper-salt', 32);
      const iv = data.slice(0, 16);
      const encrypted = data.slice(16);
      const decipher = crypto.createDecipheriv('aes-256-cbc', key, iv);
      data = Buffer.concat([decipher.update(encrypted), decipher.final()]);
    }

    // Decompress
    const json = zlib.inflateSync(data).toString();
    const payload = JSON.parse(json);

    // Verify signature if present
    if (payload.sig && payload.signer) {
      const message = JSON.stringify({
        recipient: payload.recipient,
        amount: payload.amount,
        memo: payload.memo,
        expiry: payload.expiry,
        nonce: payload.nonce
      });
      const recoveredAddress = ethers.verifyMessage(message, payload.sig);
      payload.signatureValid = recoveredAddress.toLowerCase() === payload.signer.toLowerCase();
    }

    // Check expiry
    payload.expired = payload.expiry < Math.floor(Date.now() / 1000);

    return payload;
  }

  /**
   * Execute a payment
   */
  async executePayment(payment, privateKey) {
    if (payment.expired) {
      throw new Error('Payment request has expired');
    }

    const provider = new ethers.JsonRpcProvider(this.config.rpc);
    const wallet = new ethers.Wallet(privateKey, provider);
    const usdc = new ethers.Contract(this.config.usdc, USDC_ABI, wallet);

    // USDC has 6 decimals
    const amount = ethers.parseUnits(payment.amount, 6);
    
    const tx = await usdc.transfer(payment.recipient, amount);
    const receipt = await tx.wait();
    
    return {
      txHash: receipt.hash,
      recipient: payment.recipient,
      amount: payment.amount,
      chain: this.config.chain
    };
  }

  /**
   * Scan a directory for images with hidden payments
   */
  async scanDirectory(dirPath, recursive = false) {
    const fs = require('fs');
    const path = require('path');
    const results = [];

    const scan = async (dir) => {
      const files = fs.readdirSync(dir);
      for (const file of files) {
        const fullPath = path.join(dir, file);
        const stat = fs.statSync(fullPath);
        
        if (stat.isDirectory() && recursive) {
          await scan(fullPath);
        } else if (/\.(png|bmp|tiff?)$/i.test(file)) {
          try {
            const payment = await this.extract({ imagePath: fullPath });
            if (payment) {
              results.push({ file: fullPath, payment });
            }
          } catch (e) {
            // Skip files that fail
          }
        }
      }
    };

    await scan(dirPath);
    return results;
  }

  // Helper: bytes to bits
  _bytesToBits(buffer) {
    const bits = [];
    for (const byte of buffer) {
      for (let i = 7; i >= 0; i--) {
        bits.push((byte >> i) & 1);
      }
    }
    return bits;
  }

  // Helper: bits to bytes
  _bitsToBytes(bits) {
    const bytes = [];
    for (let i = 0; i < bits.length; i += 8) {
      let byte = 0;
      for (let j = 0; j < 8 && i + j < bits.length; j++) {
        byte = (byte << 1) | bits[i + j];
      }
      bytes.push(byte);
    }
    return Buffer.from(bytes);
  }
}

module.exports = USDCWhisper;

// CLI
if (require.main === module) {
  const args = process.argv.slice(2);
  const whisper = new USDCWhisper();

  if (args[0] === 'embed') {
    const image = args[args.indexOf('--image') + 1];
    const recipient = args[args.indexOf('--recipient') + 1];
    const amount = args[args.indexOf('--amount') + 1];
    const memo = args.includes('--memo') ? args[args.indexOf('--memo') + 1] : '';
    const output = args[args.indexOf('--output') + 1];

    whisper.embed({
      inputImage: image,
      payment: { recipient, amount, memo },
      outputPath: output
    }).then(path => {
      console.log('✅ Payment embedded into:', path);
    }).catch(console.error);

  } else if (args[0] === 'extract') {
    const image = args[args.indexOf('--image') + 1];
    
    whisper.extract({ imagePath: image }).then(payment => {
      if (payment) {
        console.log('🔍 Found hidden payment:');
        console.log(`   Recipient: ${payment.recipient}`);
        console.log(`   Amount: ${payment.amount} USDC`);
        console.log(`   Memo: ${payment.memo}`);
        console.log(`   Expired: ${payment.expired}`);
        if (payment.signatureValid !== undefined) {
          console.log(`   Signature: ${payment.signatureValid ? '✅ Valid' : '❌ Invalid'}`);
        }
      } else {
        console.log('No payment found in image');
      }
    }).catch(console.error);

  } else {
    console.log('Usage:');
    console.log('  usdc-whisper embed --image <input> --recipient <addr> --amount <usdc> --output <output>');
    console.log('  usdc-whisper extract --image <input>');
  }
}
