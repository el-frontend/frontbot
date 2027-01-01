// Los modelos suelen envolver el JSON en un bloque de código aunque se pida sin él.
export function parseModelJSON(output: string): unknown {
  return JSON.parse(output.trim().replace(/^\x60\x60\x60(?:json)?\s*|\s*\x60\x60\x60$/g, ""));
}
