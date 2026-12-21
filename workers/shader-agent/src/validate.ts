export const MAX_MESSAGES = 16;
export const MAX_CONTENT_CHARS = 4000;
export const MAX_BODY_BYTES = 32_768;
export const MAX_POOL_CONTEXT_CHARS = 8000;

export type ChatRole = "user" | "assistant";

export interface ChatMessage {
  role: ChatRole;
  content: string;
}

export interface ChatRequest {
  messages: ChatMessage[];
  poolContext?: Record<string, unknown>;
}

export class ValidationError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.name = "ValidationError";
    this.status = status;
  }
}

export function sanitizeText(value: string): string {
  let cleaned = "";
  for (const char of value) {
    const code = char.charCodeAt(0);
    if (code === 9 || code === 10 || code === 13 || (code >= 32 && code !== 127)) cleaned += char;
  }
  return cleaned.replace(/\u2014/g, ", ").replace(/\u2192/g, " to ").trim();
}

export function parseChatBody(raw: string): ChatRequest {
  if (raw.length > MAX_BODY_BYTES) throw new ValidationError("Request body is too large.", 413);
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw) as unknown;
  } catch {
    throw new ValidationError("Request body must be JSON.");
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new ValidationError("Request body must be an object.");
  }
  const body = parsed as { messages?: unknown; poolContext?: unknown };
  if (!Array.isArray(body.messages) || body.messages.length === 0) {
    throw new ValidationError("messages must be a non-empty array.");
  }
  if (body.messages.length > MAX_MESSAGES) {
    throw new ValidationError(`messages cannot exceed ${MAX_MESSAGES} items.`);
  }
  const messages: ChatMessage[] = [];
  for (const item of body.messages) {
    if (!item || typeof item !== "object") throw new ValidationError("Each message must be an object.");
    const role = (item as { role?: unknown }).role;
    const content = (item as { content?: unknown }).content;
    if (role !== "user" && role !== "assistant") {
      throw new ValidationError("Each message role must be user or assistant.");
    }
    if (typeof content !== "string") throw new ValidationError("Each message content must be a string.");
    const cleaned = sanitizeText(content);
    if (!cleaned) throw new ValidationError("Each message content must be non-empty after sanitization.");
    if (cleaned.length > MAX_CONTENT_CHARS) {
      throw new ValidationError(`Each message must be at most ${MAX_CONTENT_CHARS} characters.`);
    }
    messages.push({ role, content: cleaned });
  }
  if (messages[messages.length - 1]?.role !== "user") {
    throw new ValidationError("The last message must be from the user.");
  }
  let poolContext: Record<string, unknown> | undefined;
  if (body.poolContext !== undefined) {
    if (!body.poolContext || typeof body.poolContext !== "object" || Array.isArray(body.poolContext)) {
      throw new ValidationError("poolContext must be an object.");
    }
    const encoded = JSON.stringify(body.poolContext);
    if (encoded.length > MAX_POOL_CONTEXT_CHARS) {
      throw new ValidationError("poolContext is too large.");
    }
    poolContext = JSON.parse(encoded) as Record<string, unknown>;
  }
  return { messages, poolContext };
}
