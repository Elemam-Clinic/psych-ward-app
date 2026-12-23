// فتح ملف النسخة الاحتياطية المشفرة على كمبيوتر: node open-backup.mjs <file> <out.json>
// الباسورد بيتقري من متغير البيئة WARD_BACKUP_PASSWORD. الناتج فيه بيانات مرضى: امسحه بعد الاستخدام.
import { readFileSync, writeFileSync } from "node:fs";
const [file, out] = process.argv.slice(2);
const pw = process.env.WARD_BACKUP_PASSWORD;
if (!file || !out || !pw) { console.error("usage: WARD_BACKUP_PASSWORD=… node open-backup.mjs <file> <out.json>"); process.exit(1); }
const j = JSON.parse(readFileSync(file, "utf8")), b = (s) => Buffer.from(s, "base64");
const base = await crypto.subtle.importKey("raw", new TextEncoder().encode(pw), "PBKDF2", false, ["deriveKey"]);
const key = await crypto.subtle.deriveKey({ name: "PBKDF2", salt: b(j.salt), iterations: 310000, hash: "SHA-256" }, base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
const data = JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt({ name: "AES-GCM", iv: b(j.iv) }, key, b(j.ct))));
writeFileSync(out, JSON.stringify(data.d));
console.log("Taken", data.at, Object.fromEntries(Object.entries(data.d).map(([k, v]) => [k, v.length])));
