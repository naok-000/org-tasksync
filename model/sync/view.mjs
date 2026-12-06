// Chart words for Sync.tla, small config: one Mac (device 1), one iPhone (device 3).
const MAC = 1;
const PHONE = 3;

const has = (set, e) => set.some((x) => x.id === e.id);
const unsent = (v, d) => v.known[d].some((e) => !has(v.store, e));
const behind = (v, d) => v.store.some((e) => !has(v.known[d], e));

const candidates = (k) => k.filter((e) => !k.some((o) => o.replaces.includes(e.id)));
const winner = (k) => candidates(k).reduce((w, e) => (e.id > w.id ? e : w));

const mac = (v) => {
  if (v.file[MAC] !== v.snap[MAC]) return "edit typed, not yet recorded";
  if (unsent(v, MAC)) return "edit recorded, not sent";
  if (behind(v, MAC)) return "iPhone's edit not received";
  if (winner(v.known[MAC]).id !== v.file[MAC]) return "received, not yet in org file";
  return "up to date";
};

const phone = (v) => {
  if (unsent(v, PHONE)) return "edit not sent";
  if (behind(v, PHONE)) return "Mac's edit not received";
  return "up to date";
};

export const title = "One task title, synced between Emacs on the Mac and the iPhone";

export const state = (v) => ({ Mac: mac(v), iPhone: phone(v) });

export const step = (action, from, to) => {
  const changed = (key, d) => JSON.stringify(from[key][d]) !== JSON.stringify(to[key][d]);
  const sentBy = (d) => to.store.length === new Set([...from.store, ...from.known[d]].map((e) => e.id)).size;
  switch (action) {
    case "EmacsUserEdits":
      return "you edit the title in Emacs and save";
    case "EmacsImports":
      return "Mac sync records the edit";
    case "EmacsExports":
      return "Mac sync writes the shown title into the org file";
    case "PhoneUserEdits":
      return "you edit the title on the iPhone";
    case "Pushes":
      return sentBy(MAC) ? "Mac sends its edits" : "iPhone sends its edits";
    case "Pulls":
      return changed("known", MAC) ? "Mac receives" : "iPhone receives";
    default:
      return null;
  }
};
