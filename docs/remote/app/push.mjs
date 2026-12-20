const titles = {
  claude: "Claude needs you",
  codex: "Codex needs you",
  practice: "Bellhop practice alert",
  bellhop: "Bellhop needs you",
};

export const validRid = (value) => typeof value === "string" && /^[A-Za-z0-9_-]{22}$/.test(value);

export function parsePush(value) {
  if (value?.v !== 1 || !Object.hasOwn(titles, value.kind)) return null;
  if (Object.keys(value).some((key) => !["v", "kind", "rid"].includes(key))) return null;
  if (value.rid !== undefined && !validRid(value.rid)) return null;
  return { title: titles[value.kind], rid: value.rid };
}
