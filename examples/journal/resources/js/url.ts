const schemePattern = /^([a-zA-Z][a-zA-Z0-9+.-]*):/;
const forbiddenChars = /[\u0000-\u001f\u007f\\]/;

function hasSchemePrefix(value: string): boolean {
  return schemePattern.test(value);
}

function validAbsolute(value: string, scheme: string): boolean {
  if (scheme === "mailto") return value.length > "mailto:".length;
  try {
    const parsed = new URL(value);
    return parsed.protocol === `${scheme}:` && parsed.hostname.length > 0;
  } catch {
    return false;
  }
}

export function isSafeLinkUrl(raw: string): boolean {
  if (forbiddenChars.test(raw)) return false;
  const value = raw.trim();
  if (value.length === 0) return false;
  const match = schemePattern.exec(value);
  if (!match) return true;
  const scheme = (match[1] ?? "").toLowerCase();
  if (scheme !== "http" && scheme !== "https" && scheme !== "mailto") return false;
  return validAbsolute(value, scheme);
}

export function isSafeImageSrc(raw: string): boolean {
  if (forbiddenChars.test(raw)) return false;
  const value = raw.trim();
  if (value.length === 0) return false;
  if (!hasSchemePrefix(value)) return true;
  const match = schemePattern.exec(value);
  const scheme = (match?.[1] ?? "").toLowerCase();
  if (scheme !== "http" && scheme !== "https") return false;
  return validAbsolute(value, scheme);
}
