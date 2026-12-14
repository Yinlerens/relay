import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

export interface TavernCredentials {
  handle: string;
  password: string;
}

interface EncryptedEnvelope {
  v: 1 | 2;
  salt: string;
  iv: string;
  tag: string;
  data: string;
}

function writeFileAtomicSync(filePath: string, content: string): void {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true });
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  try {
    fs.writeFileSync(tmpPath, content, { encoding: "utf8", mode: 0o600 });
    try {
      fs.chmodSync(tmpPath, 0o600);
    } catch {
      // Ignore chmod errors on Windows
    }
    fs.renameSync(tmpPath, filePath);
    try {
      fs.chmodSync(filePath, 0o600);
    } catch {
      // Ignore chmod errors on Windows
    }
  } catch (err) {
    try {
      fs.rmSync(tmpPath, { force: true });
    } catch {
      // ignore
    }
    throw err;
  }
}

export class TavernAuthStore {
  private readonly persistentKeyPath: string;

  constructor(
    private readonly authPath: string,
    private readonly legacySecretSeed: string,
    dataDir?: string
  ) {
    const dir = dataDir || path.dirname(authPath);
    this.persistentKeyPath = path.join(dir, "tavern-salt");
  }

  private getPersistentKeyMaterial(createIfMissing: boolean): string | null {
    const envOverride = process.env.RELAY_TAVERN_ENCRYPTION_KEY?.trim();
    if (envOverride) {
      return envOverride;
    }
    if (fs.existsSync(this.persistentKeyPath)) {
      try {
        const existing = fs.readFileSync(this.persistentKeyPath, "utf8").trim();
        if (existing) return existing;
      } catch {
        // fall through
      }
    }
    if (!createIfMissing) {
      return null;
    }
    const generated = crypto.randomBytes(32).toString("hex");
    writeFileAtomicSync(this.persistentKeyPath, generated);
    return generated;
  }

  private deriveKey(keyMaterial: string, salt: Buffer): Buffer {
    return crypto.scryptSync(keyMaterial, salt, 32);
  }

  private decryptEnvelope(
    envelope: EncryptedEnvelope,
    keyMaterial: string
  ): TavernCredentials | null {
    try {
      const salt = Buffer.from(envelope.salt, "base64");
      const iv = Buffer.from(envelope.iv, "base64");
      const tag = Buffer.from(envelope.tag, "base64");
      const ciphertext = Buffer.from(envelope.data, "base64");
      const key = this.deriveKey(keyMaterial, salt);

      const decipher = crypto.createDecipheriv("aes-256-gcm", key, iv);
      decipher.setAuthTag(tag);
      const plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString(
        "utf8"
      );
      const parsed = JSON.parse(plaintext) as Partial<TavernCredentials>;
      if (typeof parsed.handle !== "string" || !parsed.handle.trim()) {
        return null;
      }
      return {
        handle: parsed.handle.trim(),
        password: typeof parsed.password === "string" ? parsed.password : "",
      };
    } catch {
      return null;
    }
  }

  saveCredentials(creds: TavernCredentials): void {
    const handle = String(creds.handle || "").trim();
    const password = String(creds.password ?? "");
    if (!handle) {
      throw new Error("handle is required");
    }

    const keyMaterial = this.getPersistentKeyMaterial(true);
    if (!keyMaterial) {
      throw new Error("Failed to initialize Tavern encryption key");
    }

    const salt = crypto.randomBytes(16);
    const iv = crypto.randomBytes(12);
    const key = this.deriveKey(keyMaterial, salt);

    const cipher = crypto.createCipheriv("aes-256-gcm", key, iv);
    const plaintext = Buffer.from(JSON.stringify({ handle, password }), "utf8");
    const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const tag = cipher.getAuthTag();

    const envelope: EncryptedEnvelope = {
      v: 2,
      salt: salt.toString("base64"),
      iv: iv.toString("base64"),
      tag: tag.toString("base64"),
      data: encrypted.toString("base64"),
    };

    writeFileAtomicSync(this.authPath, JSON.stringify(envelope));
  }

  loadCredentials(): TavernCredentials | null {
    if (!fs.existsSync(this.authPath)) {
      return null;
    }
    try {
      const raw = fs.readFileSync(this.authPath, "utf8");
      const parsed = JSON.parse(raw) as Partial<EncryptedEnvelope>;
      if (
        (parsed.v !== 1 && parsed.v !== 2) ||
        typeof parsed.salt !== "string" ||
        typeof parsed.iv !== "string" ||
        typeof parsed.tag !== "string" ||
        typeof parsed.data !== "string"
      ) {
        return null;
      }

      const envelope: EncryptedEnvelope = {
        v: parsed.v,
        salt: parsed.salt,
        iv: parsed.iv,
        tag: parsed.tag,
        data: parsed.data,
      };

      if (envelope.v === 2) {
        const persistentKey = this.getPersistentKeyMaterial(false);
        if (!persistentKey) return null;
        return this.decryptEnvelope(envelope, persistentKey);
      }

      // Legacy v1 ciphertext: try legacy RELAY_TOKEN seed first, then persistent key; migrate to v2 seamlessly
      const legacySeed = this.legacySecretSeed.trim();
      let decrypted: TavernCredentials | null = null;
      if (legacySeed) {
        decrypted = this.decryptEnvelope(envelope, legacySeed);
      }
      if (!decrypted) {
        const persistentKey = this.getPersistentKeyMaterial(false);
        if (persistentKey) {
          decrypted = this.decryptEnvelope(envelope, persistentKey);
        }
      }
      if (decrypted) {
        try {
          this.saveCredentials(decrypted);
        } catch {
          // Non-fatal if migration write fails (e.g. read-only directory)
        }
      }
      return decrypted;
    } catch {
      return null;
    }
  }

  clearCredentials(): void {
    try {
      if (fs.existsSync(this.authPath)) {
        fs.unlinkSync(this.authPath);
      }
    } catch {
      // ignore
    }
  }
}
