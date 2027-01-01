// Una captura o una respuesta del modelo también puede contener una credencial.
export function assertNoCredentials(value: unknown) {
  const text = JSON.stringify(value);
  const configured = [process.env.ANTHROPIC_API_KEY, process.env.FRONTBOT_ANTHROPIC_API_KEY,
    process.env.OPENAI_API_KEY, process.env.FRONTBOT_OPENAI_API_KEY];
  if (configured.some(key => key && text.includes(key)) || /\b(?:sk-[\w-]{16,}|Bearer\s+[\w.=-]{16,})/i.test(text)) {
    throw new Error("reliability_response_invalid");
  }
}
