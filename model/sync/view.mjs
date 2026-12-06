// Chart words for Sync.tla, small config: one Mac (device 1), one iPhone (device 3).
const MAC = 1;
const PHONE = 3;

const has = (set, e) => set.some((x) => x.id === e.id);
const unsent = (v, d) => v.known[d].some((e) => !has(v.store, e));
const behind = (v, d) => v.store.some((e) => !has(v.known[d], e));

const candidates = (k) => k.filter((e) => !k.some((o) => o.replaces.includes(e.id)));
const winner = (k) => candidates(k).reduce((w, e) => (e.id > w.id ? e : w));

const mac = (v) => {
  if (v.file[MAC] !== v.snap[MAC]) return "edit typed, not yet sent";
  if (winner(v.store).id !== v.file[MAC]) return "store has news not in org file";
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
  switch (action) {
    case "EmacsUserEdits":
      return "you edit the title in Emacs and save";
    case "EmacsImportsAndPushes":
      return "Mac sync sends the edit";
    case "EmacsExports":
      return "Mac sync pulls and writes the shown title into the org file";
    case "PhoneUserEdits":
      return "you edit the title on the iPhone";
    case "Pushes":
      return "iPhone sends its edits";
    case "Pulls":
      return "iPhone receives";
    default:
      return null;
  }
};
