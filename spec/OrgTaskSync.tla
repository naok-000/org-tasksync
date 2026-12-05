---------------------------- MODULE OrgTaskSync ----------------------------
(***************************************************************************)
(* A model of org-tasksync: two Emacs devices and an iPhone exchanging     *)
(* per-writer operation logs (docs/protocol.md), with the Emacs sync step  *)
(* as implemented by `org-tasksync-sync-local' in emacs/org-tasksync.el.   *)
(*                                                                         *)
(* docs/code-map.md maps every operator below to the Elisp function it    *)
(* models.  Keep the two in step: CI does not detect drift.                *)
(*                                                                         *)
(* Abstractions:                                                           *)
(*  - A heading has two fields: `val' (stands for title, todo, priority,   *)
(*    tags, dates, properties; body conflicts are not modeled) and `arch'  *)
(*    (the `archived' field, shown in Org as the ARCHIVE tag).             *)
(*  - Org files are forests: a heading has a file and a parent heading in  *)
(*    the same file.  Sibling order and text are not modeled.              *)
(*  - ReadBack(v) is what Org reads back after `v' was written; it may    *)
(*    differ from `v' (a title starting with a TODO keyword, for example). *)
(*  - Timestamps follow the HLC of protocol §5.1 with whole ticks: one    *)
(*    more than the largest seen, or, with ClockJump, possibly two (a      *)
(*    clock running ahead).  Ties are broken by writer, then seq.          *)
(*  - The archive method is `tag'; archive files, the git transport,       *)
(*    encryption, keywords, duplicate IDs, missing files and the bulk      *)
(*    limit are left out.                                                  *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    NHeads,          \* heading ids are 1..NHeads
    InitTree,        \* initial parent of each heading created at start (0: top), or -1
    InitFile,        \* initial file of each heading created at start
    MaxUser,         \* user actions (Emacs and iPhone) in one behavior
    MaxSync,         \* Emacs syncs in one behavior
    ReadBackDiffers, \* TRUE: Org reads the value "w" back as "b"
    PhoneUnarchive,  \* TRUE: the iPhone may also unarchive
    BatchDelivery,   \* TRUE: deliver the whole remaining log at once
    CheckSettle,     \* TRUE: check convergence from every reachable state
    ClockJump        \* TRUE: a writer's clock may run one tick ahead

Emacs   == {"A", "B"}
Phone   == "P"
Writers == Emacs \cup {Phone}
\* Writer ids compare as strings in the protocol; any fixed order will do.
Rank    == [w \in Writers |-> IF w = "A" THEN 1 ELSE IF w = "B" THEN 2 ELSE 3]
Heads   == 1..NHeads
Nil     == 0
Files   == {"F1", "F2"}
Inbox   == "F1"
Vals    == {"a", "b", "w"}
ReadBack(v) == IF ReadBackDiffers /\ v = "w" THEN "b" ELSE v
Kinds   == {"val", "arch", "place", "create"}
Jumps   == IF ClockJump THEN {0, 1} ELSE {0}

-----------------------------------------------------------------------------
(* Operations (protocol §3) *)

Op(kind, id, field, v, a, parent, file) ==
    [kind |-> kind, id |-> id, field |-> field, v |-> v, a |-> a,
     parent |-> parent, file |-> file, ts |-> 0, dev |-> "A", seq |-> 0, key |-> 0]
CreateOp(h, r)   == Op("create", h, "all", r.val, r.arch, r.parent, r.file)
SetValOp(h, v)   == Op("set", h, "val", v, FALSE, Nil, Inbox)
SetArchOp(h, a)  == Op("set", h, "arch", "-", a, Nil, Inbox)
MoveOp(h, p, f)  == Op("move", h, "place", "-", FALSE, p, f)
NoOp             == Op("none", 0, "none", "-", FALSE, Nil, Inbox)

KindOf(o) == IF o.kind = "create" THEN "create"
             ELSE IF o.kind = "move" THEN "place"
             ELSE o.field

\* `org-tasksync--op<' compares (ts, dev, seq); Key encodes that order in
\* one number (seq stays below 1000 here), stored in each op when stamped.
Key(ts, dev, seq) == (ts * 4 + Rank[dev]) * 1000 + seq
Less(x, y) == x.key < y.key
MaxOp(S) == CHOOSE o \in S : \A p \in S : p.key <= o.key
MinOp(S) == CHOOSE o \in S : \A p \in S : o.key <= p.key
MaxNat(S) == CHOOSE n \in S : \A m \in S : m <= n
MinNat(S) == CHOOSE n \in S : \A m \in S : n <= m
Range(s) == {s[i] : i \in 1..Len(s)}

RECURSIVE Cat(_, _)
\* The sequences f[1] \o ... \o f[n].
Cat(f, n) == IF n = 0 THEN <<>> ELSE Cat(f, n - 1) \o f[n]

-----------------------------------------------------------------------------
(* Merged state (protocol §5, `org-tasksync-reduce') *)

\* Each field is set by the last op in (ts, dev, seq) order among the ops
\* setting it and the first create; later creates only fill unset fields,
\* and every create here carries every field, so they never win.
Node(ops, h) ==
    LET mine == TLCEval({o \in ops : o.id = h})
        cr   == TLCEval({o \in mine : o.kind = "create"})
        c1   == IF cr = {} THEN {} ELSE {MinOp(cr)}
        vs   == TLCEval({o \in mine : o.kind = "set" /\ o.field = "val"} \cup c1)
        as   == TLCEval({o \in mine : o.kind = "set" /\ o.field = "arch"} \cup c1)
        ps   == TLCEval({o \in mine : o.kind = "move"} \cup c1)
    IN [created |-> cr # {},
        first   |-> IF cr = {} THEN NoOp ELSE MinOp(cr),
        val     |-> IF vs = {} THEN "-" ELSE MaxOp(vs).v,
        arch    |-> IF as = {} THEN FALSE ELSE MaxOp(as).a,
        parent  |-> IF ps = {} THEN Nil ELSE MaxOp(ps).parent,
        file    |-> IF ps = {} THEN Inbox ELSE MaxOp(ps).file]

\* TLCEval: build the function once instead of on each application.
Merge(ops) == TLCEval([h \in Heads |-> Node(ops, h)])

RECURSIVE Walk(_, _, _, _)
\* The parent walk of `org-tasksync--tree': <<where it stopped, ids walked>>.
Walk(M, cur, seen, n) ==
    IF n = 0 \/ cur = Nil \/ cur \in seen THEN <<cur, seen>>
    ELSE Walk(M, IF M[cur].created THEN M[cur].parent ELSE Nil, seen \cup {cur}, n - 1)

\* Effective parent (protocol §3.1, `org-tasksync--tree').
EffParent(M, h) ==
    LET p == M[h].parent
    IN IF p = Nil \/ ~M[p].created THEN Nil
       ELSE LET r == Walk(M, p, {h}, NHeads + 1)
            IN IF r[1] = h /\ h = MinNat(r[2]) THEN Nil ELSE p

RECURSIVE Depth(_, _, _)
Depth(ep, h, n) == IF n = 0 \/ ep[h] = Nil THEN 0 ELSE 1 + Depth(ep, ep[h], n - 1)
RECURSIVE Root(_, _, _)
Root(ep, h, n) == IF n = 0 \/ ep[h] = Nil THEN h ELSE Root(ep, ep[h], n - 1)
RECURSIVE EArch(_, _, _, _)
EArch(M, ep, h, n) == M[h].arch \/ (n > 0 /\ ep[h] # Nil /\ EArch(M, ep, ep[h], n - 1))

\* Values derived from a merged state: effective parent, file
\* (`org-tasksync-effective-file'), archived (`...-effectively-archived-p')
\* and depth.
Derive(M) ==
    LET ep == TLCEval([h \in Heads |-> EffParent(M, h)])
    IN TLCEval(
       [ep    |-> ep,
        ef    |-> [h \in Heads |-> M[Root(ep, h, NHeads)].file],
        earch |-> [h \in Heads |-> EArch(M, ep, h, NHeads)],
        depth |-> [h \in Heads |-> Depth(ep, h, NHeads)]])

-----------------------------------------------------------------------------
(* Org files of one Emacs device *)

Absent == [in |-> FALSE, file |-> Inbox, parent |-> Nil, val |-> "-", arch |-> FALSE]
Heading(f, p, v, a) == [in |-> TRUE, file |-> f, parent |-> p, val |-> v, arch |-> a]

RECURSIVE Under(_, _, _, _)
Under(O, x, h, n) ==
    IF x = h THEN TRUE
    ELSE IF n = 0 \/ x = Nil \/ ~O[x].in THEN FALSE
    ELSE Under(O, O[x].parent, h, n - 1)

\* The subtree of h, h included.
Sub(O, h) == TLCEval({x \in Heads : O[x].in /\ Under(O, x, h, NHeads)})

\* Cut the subtree of h and paste it under q (Nil: top level) in file f.
MoveSub(O, h, f, q) ==
    LET sub == Sub(O, h)
    IN TLCEval([x \in Heads |-> IF x = h THEN [O[x] EXCEPT !.file = f, !.parent = q]
                                ELSE IF x \in sub THEN [O[x] EXCEPT !.file = f]
                                ELSE O[x]])
DelSub(O, h) == LET sub == Sub(O, h) IN TLCEval([x \in Heads |-> IF x \in sub THEN Absent ELSE O[x]])

\* `org-tasksync--write-entry': the heading line (val and the ARCHIVE tag)
\* is rewritten when one of its fields differs from OLD, what was read.
WriteFields(O, h, n, old) ==
    IF n.val # old.val \/ n.arch # old.arch
    THEN [O EXCEPT ![h].val = ReadBack(n.val), ![h].arch = n.arch]
    ELSE O

-----------------------------------------------------------------------------
(* The cache, `(org-tasksync--cache)' of `org-tasksync-cached' entries *)

\* No values: nil in `org-tasksync-cached'.  A created heading has no "-".
NoMerged == [val |-> "-", arch |-> FALSE]
NoCached == [has |-> FALSE, parent |-> Nil, file |-> Inbox,
             readBack |-> NoMerged, merged |-> NoMerged]
Cached(p, f, shown, merged) ==
    [has |-> TRUE, parent |-> p, file |-> f,
     readBack |-> [val |-> shown.val, arch |-> shown.arch], merged |-> merged]

-----------------------------------------------------------------------------
VARIABLES
    log,      \* log[w]: the ops writer w appended
    got,      \* got[d][w]: how many of w's ops device d has received
    org,      \* org[e][h]: heading h in the org buffers of Emacs e
    cache,    \* cache[e][h]: (org-tasksync--cache)
    dirty,    \* dirty[e]: files of e with unsaved changes
    touched,  \* ghost: <<h, kind>> the user changed on e since its last full sync
    snap,     \* ghost: org[e] as it was after e's last sync looked at it
    nUser, nSync,
    problem,  \* ghost: the first property violation seen, or ""
    act       \* ghost: the last step, for reading traces

vars == <<log, got, org, cache, dirty, touched, snap, nUser, nSync, problem, act>>
\* States that differ only in `act' are the same state.
View == <<log, got, org, cache, dirty, touched, snap, nUser, nSync, problem>>

G == [log |-> log, got |-> got, org |-> org, cache |-> cache, dirty |-> dirty]

Got(g, d, w) == IF d = w THEN Len(g.log[w]) ELSE g.got[d][w]
Seen(g, d) == TLCEval(UNION {{g.log[w][i] : i \in 1..Got(g, d, w)} : w \in Writers})
MaxTs(ops) == IF ops = {} THEN 0 ELSE MaxNat(TLCEval({o.ts : o \in ops}))
Stamp(tmpl, w, ts0, seq0) ==
    TLCEval([i \in 1..Len(tmpl) |->
               [tmpl[i] EXCEPT !.ts = ts0 + i, !.dev = w, !.seq = seq0 + i,
                               !.key = Key(ts0 + i, w, seq0 + i)]])

-----------------------------------------------------------------------------
(* Step 3: local edits (`org-tasksync--local-ops') *)

\* `org-tasksync--diff-entry' with `--field-ops' and `--move-ops'.
DiffOps(h, M, O, C) ==
    IF ~M[h].created THEN <<CreateOp(h, O[h])>>
    ELSE IF ~C[h].has THEN <<>>
    ELSE
      LET e  == O[h]
          b  == C[h]
          fv == IF e.val = b.readBack.val \/ e.val = M[h].val THEN <<>> ELSE <<SetValOp(h, e.val)>>
          fa == IF e.arch = b.readBack.arch \/ e.arch = M[h].arch THEN <<>> ELSE <<SetArchOp(h, e.arch)>>
          At(p, f) == e.parent = p /\ (p # Nil \/ e.file = f)
          \* `org-tasksync--merged-place-p': the merged parent link, not the
          \* effective parent; a link to a parent not created is no place.
          link == IF M[h].parent # Nil /\ M[M[h].parent].created THEN M[h].parent ELSE Nil
          mv == IF At(b.parent, b.file) \/ At(link, M[h].file) THEN <<>>
                ELSE <<MoveOp(h, e.parent, e.file)>>
      IN fv \o fa \o mv

RECURSIVE MovedAway(_, _, _, _, _)
\* `org-tasksync--moved-away-with-ancestor-p', walking up from p.
MovedAway(C, ent, p, seen, n) ==
    IF n = 0 \/ p = Nil \/ p \in seen \/ ~C[p].has THEN FALSE
    ELSE IF C[p].readBack.arch /\ p \notin ent THEN TRUE
    ELSE MovedAway(C, ent, C[p].parent, seen \cup {p}, n - 1)

\* `org-tasksync--vanished-ops' with `--vanished-p'.  The prior place of the
\* cache is always empty here: it only survives a sync that stopped before
\* saving.  Archive files, and so the edits read from them, are not modeled.
VanishedOps(M, X, C, D, ent) ==
    IF D # {} THEN <<>>
    ELSE LET V == TLCEval({h \in Heads : C[h].has /\ h \notin ent /\ ~C[h].readBack.arch
                                         /\ M[h].created})
             \* Archived already, moved away inside an archived subtree, under a
             \* vanished effective parent in the merged state, or under a parent
             \* archived in the merged state and gone from the files: no archive
             \* operation.
             Archive(h) == LET p == C[h].parent
                           IN /\ ~M[h].arch
                              /\ ~MovedAway(C, ent, p, {}, NHeads)
                              /\ X.ep[h] \notin V
                              /\ ~(p # Nil /\ X.earch[p] /\ p \notin ent)
         IN Cat([h \in Heads |-> IF h \in V /\ Archive(h)
                                 THEN <<SetArchOp(h, TRUE)>> ELSE <<>>], NHeads)

-----------------------------------------------------------------------------
(* Step 4: writing the merged state (`org-tasksync--apply') *)

\* `org-tasksync--record-in-cache', and `--record-hidden' when `shown' has
\* arch TRUE for a heading not in the org files.  `shown' is the heading as
\* read back; p and f are the merged place, or the place read for `waiting'
\* and for `deferred' with an entry.
Record(st, h, p, f, shown, merged) == [st EXCEPT !.cache[h] = Cached(p, f, shown, merged)]

\* `org-tasksync--update-present', with `--move-into-place' and
\* `--update-in-place'.  c is the context of the run.
UpdatePresent(c, st, h) ==
    LET O    == st.org
        n    == c.M[h]
        nv   == [val |-> n.val, arch |-> n.arch]
        ep   == c.X.ep[h]
        ef   == c.X.ef[h]
        en   == c.E[h]
        \* `org-tasksync--buffer-with-id': the target, the file it was read
        \* from, or a buffer this run changed (where a moved ancestor took it).
        here == IF O[h].in /\ O[h].file = ef THEN ef
                ELSE IF O[h].in /\ O[h].file = en.file THEN en.file
                ELSE IF O[h].in /\ O[h].file \notin c.D THEN O[h].file
                ELSE "none"
        sub  == Sub(O, h)
        inPlace  == here = ef /\ O[h].parent = ep
        fits     == ep = Nil \/ (ep \notin sub /\ O[ep].in /\ O[ep].file = ef)
        backFits == en.parent = Nil
                    \/ (en.parent \notin sub /\ O[en.parent].in /\ O[en.parent].file = here)
    IN
    \* The `deferred' outcome with the entry: read, and its edits recorded,
    \* so cached as read, at the place read.  Nothing was written: no merged
    \* values, so the cache does not count as current.
    IF en.file \in c.D \/ ef \in c.D THEN Record(st, h, en.parent, en.file, en, NoMerged)
    ELSE IF here = "none" THEN st
    ELSE IF inPlace \/ fits THEN
        \* In place: write the fields, read back, record at the merged place.
        LET O2 == IF inPlace THEN O ELSE MoveSub(O, h, ef, ep)
            O3 == WriteFields(O2, h, n, en)
        IN Record([st EXCEPT !.org = O3], h, ep, ef, O3[h], nv)
    ELSE
        \* The parent is not there: put the subtree back under its old
        \* parent in `here' and write the fields where it is: the `waiting'
        \* outcome, recorded with where-read.
        LET O2 == IF backFits THEN MoveSub(O, h, here, en.parent) ELSE DelSub(O, h)
            O3 == IF O2[h].in THEN WriteFields(O2, h, n, O2[h]) ELSE O2
            st3 == [st EXCEPT !.org = O3, !.lost = @ \cup (IF backFits THEN {} ELSE sub)]
        IN IF O3[h].in /\ O3[h].file \notin c.D
           THEN Record(st3, h, O3[h].parent, O3[h].file, O3[h], nv)
           ELSE st3

\* `org-tasksync--insert-absent' (no archive files: `--bring-back' finds nothing).
InsertAbsent(c, st, h) ==
    LET O    == st.org
        n    == c.M[h]
        nv   == [val |-> n.val, arch |-> n.arch]
        ep   == c.X.ep[h]
        ef   == c.X.ef[h]
    IN
    IF ef \in c.D THEN st
    ELSE IF O[h].in /\ O[h].file = ef THEN
        \* Carried here inside an ancestor: `--move-into-place' puts it under
        \* its effective parent, or leaves it (`waiting', not cached).
        LET sub     == Sub(O, h)
            inPlace == O[h].parent = ep
            fits    == ep = Nil \/ (ep \notin sub /\ O[ep].in /\ O[ep].file = ef)
            O2      == IF inPlace THEN O ELSE MoveSub(O, h, ef, ep)
            O3      == WriteFields(O2, h, n, O2[h])
        IN IF inPlace \/ fits THEN Record([st EXCEPT !.org = O3], h, ep, ef, O3[h], nv) ELSE st
    ELSE IF ep = Nil \/ (O[ep].in /\ O[ep].file = ef) THEN
        LET O3 == [O EXCEPT ![h] = Heading(ef, ep, ReadBack(n.val), n.arch)]
        IN Record([st EXCEPT !.org = O3], h, ep, ef, O3[h], nv)
    ELSE st

\* `org-tasksync--apply-node' with `--cache-current-p' and `--shown-as-merged-p'.
\* Returning st unchanged stands for the `unchanged' and `deferred' outcomes.
ApplyNode(c, st, h) ==
    LET n      == c.M[h]
        nv     == [val |-> n.val, arch |-> n.arch]
        ep     == c.X.ep[h]
        ef     == c.X.ef[h]
        hasE   == h \in c.ent
        en     == c.E[h]
        b      == c.C[h]
        cached == hasE /\ b.has /\ b.parent = en.parent /\ b.file = en.file
                  /\ b.merged = nv /\ b.readBack = [val |-> en.val, arch |-> en.arch]
        sam    == hasE /\ en.parent = ep /\ en.file = ef
                  /\ (cached \/ (n.val = en.val /\ n.arch = en.arch))
    IN
    IF sam THEN (IF cached THEN st ELSE Record(st, h, ep, ef, en, nv))
    ELSE IF hasE THEN UpdatePresent(c, st, h)
    ELSE IF b.has /\ b.file \in c.D THEN st
    \* Missing while a file has unsaved changes: it may have been pasted there.
    ELSE IF c.D # {} /\ b.has /\ ~b.readBack.arch THEN st
    ELSE IF c.X.earch[h] THEN
        (IF b.has THEN Record(st, h, ep, ef, [val |-> n.val, arch |-> TRUE], nv) ELSE st)
    ELSE InsertAbsent(c, st, h)

RECURSIVE ApplyAll(_, _, _, _)
ApplyAll(c, ids, i, st) ==
    IF i > Len(ids) THEN st ELSE ApplyAll(c, ids, i + 1, ApplyNode(c, st, ids[i]))

\* `org-tasksync--ids-to-write': parents first, then creation order.
Before(M, X, a, b) ==
    \/ X.depth[a] < X.depth[b]
    \/ X.depth[a] = X.depth[b] /\ Less(M[a].first, M[b].first)
    \/ X.depth[a] = X.depth[b] /\ M[a].first = M[b].first /\ a < b

RECURSIVE SortIds(_, _, _)
SortIds(S, M, X) ==
    IF S = {} THEN <<>>
    ELSE LET m == CHOOSE x \in S : \A y \in S : y = x \/ Before(M, X, x, y)
         IN <<m>> \o SortIds(S \ {m}, M, X)

-----------------------------------------------------------------------------
(* The whole sync, `org-tasksync-sync-local', as a function of the system *)

SyncF(g, e, jump) ==
    LET ops  == Seen(g, e)
        M    == Merge(ops)
        O    == g.org[e]
        C    == g.cache[e]
        D    == g.dirty[e]
        \* Step 2 (`org-tasksync--collect'): files with unsaved changes are skipped.
        ent  == TLCEval({h \in Heads : O[h].in /\ O[h].file \notin D})
        tmpl == Cat([h \in Heads |-> IF h \in ent THEN DiffOps(h, M, O, C) ELSE <<>>], NHeads)
                \o VanishedOps(M, Derive(M), C, D, ent)
        new  == Stamp(tmpl, e, MaxTs(ops) + jump, Len(g.log[e]))
        M2   == Merge(ops \cup Range(new))
        X2   == Derive(M2)
        ctx  == [M |-> M2, X |-> X2, ent |-> ent, E |-> O, C |-> C, D |-> D]
        st   == ApplyAll(ctx, SortIds({h \in Heads : M2[h].created}, M2, X2), 1,
                         [org |-> O, cache |-> C, lost |-> {}])
    IN [g    |-> [g EXCEPT !.log[e] = @ \o new, !.org[e] = st.org, !.cache[e] = st.cache],
        new  |-> new, M2 |-> M2, X2 |-> X2, ent |-> ent, D |-> D, O |-> O, lost |-> st.lost]

-----------------------------------------------------------------------------
(* Properties checked at each sync *)

\* No spurious operation: every op is for a change the user made here.
Spurious(r, e) == {o \in Range(r.new) : <<o.id, KindOf(o)>> \notin touched[e]}

SamePlace(x, y) == x.parent = y.parent /\ (x.parent # Nil \/ x.file = y.file)

RECURSIVE TopDeleted(_, _, _, _)
\* The topmost heading of the deleted subtree h was in, by the parents in s.
TopDeleted(s, del, h, n) ==
    IF n = 0 \/ s[h].parent \notin del THEN h ELSE TopDeleted(s, del, s[h].parent, n - 1)

\* No lost edit: after a sync that read a heading changed since the last
\* sync, the merged state has the change.  A deletion counts once no file
\* has unsaved changes (deletions are not recorded before that, by design),
\* and is recorded as the archiving of the top of the deleted subtree.  A
\* heading moved out of it on another device meanwhile is archived too, but
\* this does not check that.  A move is
\* kept when the merged parent link is the new one, even if the effective
\* parent differs: a cycle of concurrent moves is broken by ignoring one
\* link (protocol §3.1).
LostEdits(r, e) ==
    LET s   == snap[e]
        O   == r.O
        del == {h \in Heads : r.D = {} /\ s[h].in /\ ~O[h].in}
    IN {h \in r.ent :
          \/ s[h].in /\ O[h].val # s[h].val /\ r.M2[h].val # O[h].val
          \/ s[h].in /\ O[h].arch # s[h].arch /\ r.M2[h].arch # O[h].arch
          \/ s[h].in /\ ~SamePlace(O[h], s[h]) /\ ~SamePlace(r.M2[h], O[h])
          \/ ~s[h].in /\ ~r.M2[h].created}
       \cup
       {h \in del : ~r.X2.earch[TopDeleted(s, del, h, NHeads)]}

-----------------------------------------------------------------------------
(* Convergence: from any state, if users stop, save everything, and every *)
(* device syncs twice with all logs delivered, all devices show the merged *)
(* state and one more round records nothing.                               *)

SaveAll(g)    == [g EXCEPT !.dirty = [e \in Emacs |-> {}]]
DeliverAll(g) == [g EXCEPT !.got = [d \in Writers |-> [w \in Writers |-> Len(g.log[w])]]]
Round(g, order) ==
    LET g1 == DeliverAll(SyncF(DeliverAll(g), order[1], 0).g)
    IN DeliverAll(SyncF(g1, order[2], 0).g)

AllOps(g) == UNION {Range(g.log[w]) : w \in Writers}

\* What Emacs e shows differs from the merged state in these headings.
Disagree(g, e) ==
    LET M == Merge(AllOps(g))
        X == Derive(M)
        O == g.org[e]
    IN {h \in Heads :
          IF M[h].created /\ ~X.earch[h]
          THEN O[h] # Heading(X.ef[h], X.ep[h], ReadBack(M[h].val), M[h].arch)
          ELSE O[h].in /\ ~O[h].arch /\ ~X.earch[h]}

SettleProblems(order) ==
    LET g2 == Round(Round(SaveAll(G), order), order)
        r1 == SyncF(g2, order[1], 0)
        r2 == SyncF(DeliverAll(r1.g), order[2], 0)
    IN [disagree |-> [e \in Emacs |-> Disagree(g2, e)],
        third    |-> Len(r1.new) + Len(r2.new)]

Converges ==
    CheckSettle =>
      \A order \in {<<"A", "B">>, <<"B", "A">>} :
        LET p == SettleProblems(order)
        IN IF p.third = 0 /\ \A e \in Emacs : p.disagree[e] = {} THEN TRUE
           ELSE PrintT(<<"settle", order, p>>) /\ FALSE

NoProblem == problem = ""


-----------------------------------------------------------------------------
(* Initial state: headings 1..k created by A, delivered and shown everywhere *)

InitHeads == {h \in Heads : InitTree[h] # -1}
InitOps ==
    LET hs == SortIds(InitHeads, [h \in Heads |-> [first |-> NoOp]],
                      [depth |-> [h \in Heads |-> 0]])
    IN [i \in 1..Len(hs) |->
          [CreateOp(hs[i], [val |-> "a", arch |-> FALSE, parent |-> InitTree[hs[i]], file |-> InitFile[hs[i]]])
           EXCEPT !.ts = i, !.seq = i, !.key = Key(i, "A", i)]]
InitOrg == [h \in Heads |-> IF h \in InitHeads THEN Heading(InitFile[h], InitTree[h], "a", FALSE) ELSE Absent]
InitCache == [h \in Heads |-> IF h \in InitHeads
                              THEN Cached(InitTree[h], InitFile[h], InitOrg[h], [val |-> "a", arch |-> FALSE])
                              ELSE NoCached]

Init ==
    /\ log = [w \in Writers |-> IF w = "A" THEN InitOps ELSE <<>>]
    /\ got = [d \in Writers |-> [w \in Writers |-> IF w = "A" THEN Len(InitOps) ELSE 0]]
    /\ org = [e \in Emacs |-> InitOrg]
    /\ cache = [e \in Emacs |-> InitCache]
    /\ dirty = [e \in Emacs |-> {}]
    /\ touched = [e \in Emacs |-> {}]
    /\ snap = [e \in Emacs |-> InitOrg]
    /\ nUser = 0 /\ nSync = 0
    /\ problem = ""
    /\ act = <<"init">>

-----------------------------------------------------------------------------
(* Actions *)

UsedIds == {h \in Heads : (\E w \in Writers : \E i \in 1..Len(log[w]) : log[w][i].id = h)
                          \/ \E e \in Emacs : org[e][h].in}

UserStep(e, O2, files, marks, a) ==
    /\ nUser < MaxUser
    /\ act' = a
    /\ org' = [org EXCEPT ![e] = O2]
    /\ dirty' = [dirty EXCEPT ![e] = @ \cup files]
    /\ touched' = [touched EXCEPT ![e] = @ \cup marks]
    /\ nUser' = nUser + 1
    /\ UNCHANGED <<log, got, cache, snap, nSync, problem>>

EditVal(e, h, v) ==
    LET O == org[e] IN
    /\ O[h].in /\ ReadBack(v) # O[h].val
    /\ UserStep(e, [O EXCEPT ![h].val = ReadBack(v)], {O[h].file}, {<<h, "val">>}, <<"edit", e, h, ReadBack(v)>>)

ToggleArchive(e, h) ==
    LET O == org[e] IN
    /\ O[h].in
    /\ UserStep(e, [O EXCEPT ![h].arch = ~@], {O[h].file}, {<<h, "arch">>}, <<"toggle-archive-tag", e, h>>)

Refile(e, h, f, q) ==
    LET O == org[e] IN
    /\ O[h].in
    /\ IF q = Nil THEN TRUE ELSE O[q].in /\ O[q].file = f /\ q \notin Sub(O, h)
    /\ ~(O[h].parent = q /\ O[h].file = f)
    /\ UserStep(e, MoveSub(O, h, f, q), {O[h].file, f}, {<<h, "place">>}, <<"refile", e, h, f, q>>)

Delete(e, h) ==
    LET O == org[e] IN
    /\ O[h].in
    /\ UserStep(e, DelSub(O, h), {O[h].file}, {<<x, "arch">> : x \in Sub(O, h)}, <<"delete", e, h>>)

Add(e, h, f, q) ==
    LET O == org[e] IN
    /\ h \notin UsedIds
    /\ IF q = Nil THEN TRUE ELSE O[q].in /\ O[q].file = f
    /\ UserStep(e, [O EXCEPT ![h] = Heading(f, q, "a", FALSE)], {f}, {<<h, "create">>}, <<"add", e, h, f, q>>)

Save(e, f) ==
    /\ f \in dirty[e]
    /\ dirty' = [dirty EXCEPT ![e] = @ \ {f}]
    /\ act' = <<"save", e, f>>
    /\ UNCHANGED <<log, got, org, cache, touched, snap, nUser, nSync, problem>>

\* `\E x \in {v}' has TLC compute v once; a LET would be computed again at
\* each use in an action.
Sync(e) ==
    /\ nSync < MaxSync
    /\ \E j \in Jumps : \E r \in {SyncF(G, e, j)} :
       LET D  == r.D
           O2 == r.g.org[e]
       IN \E sp \in {Spurious(r, e)} : \E le \in {LostEdits(r, e)} :
       /\ log' = r.g.log
       /\ org' = r.g.org
       /\ cache' = r.g.cache
       /\ touched' = [touched EXCEPT ![e] =
                     IF D = {} THEN {} ELSE {t \in @ : t[1] \notin r.ent}]
       /\ snap' = [snap EXCEPT ![e] =
                  [h \in Heads |-> IF \/ O2[h].in /\ O2[h].file \notin D
                                      \/ ~O2[h].in /\ D = {}
                                   THEN O2[h] ELSE @[h]]]
       /\ nSync' = nSync + 1
       /\ act' = <<"sync", e, r.new>>
       /\ problem' = IF problem # "" THEN problem
                  ELSE IF r.lost # {} THEN "sync dropped headings"
                  ELSE IF sp # {} THEN "spurious operation"
                  ELSE IF le # {} THEN "lost edit"
                  ELSE ""
       /\ UNCHANGED <<got, dirty, nUser>>

Deliver(d, w) ==
    /\ d # w
    /\ got[d][w] < Len(log[w])
    /\ got' = [got EXCEPT ![d][w] = IF BatchDelivery THEN Len(log[w]) ELSE @ + 1]
    /\ act' = <<"deliver", w, d, got'[d][w]>>
    /\ UNCHANGED <<log, org, cache, dirty, touched, snap, nUser, nSync, problem>>

\* The iPhone writes ops from the merged state it has received.
PhoneStep(tmpl) ==
    /\ nUser < MaxUser
    /\ \E j \in Jumps : \E new \in {Stamp(tmpl, Phone, MaxTs(Seen(G, Phone)) + j, Len(log[Phone]))} :
         /\ log' = [log EXCEPT ![Phone] = @ \o new]
         /\ act' = <<"phone", new>>
    /\ nUser' = nUser + 1
    /\ UNCHANGED <<got, org, cache, dirty, touched, snap, nSync, problem>>

PhoneView == LET M == Merge(Seen(G, Phone)) IN [M |-> M, X |-> Derive(M)]
Visible(V, h) == V.M[h].created /\ ~V.X.earch[h]

RECURSIVE PhoneUnder(_, _, _, _)
PhoneUnder(ep, x, h, n) ==
    IF x = h THEN TRUE ELSE IF n = 0 \/ x = Nil THEN FALSE ELSE PhoneUnder(ep, ep[x], h, n - 1)

PhoneAction ==
    \E V \in {PhoneView} :
    \/ \E h \in Heads, v \in Vals :
         Visible(V, h) /\ v # V.M[h].val /\ PhoneStep(<<SetValOp(h, v)>>)
    \/ \E h \in Heads :
         Visible(V, h) /\ PhoneStep(<<SetArchOp(h, TRUE)>>)
    \/ \E h \in Heads :
         PhoneUnarchive /\ V.M[h].created /\ V.M[h].arch /\ PhoneStep(<<SetArchOp(h, FALSE)>>)
    \/ \E h \in Heads, q \in Heads \cup {Nil}, f \in Files :
         /\ Visible(V, h)
         /\ IF q = Nil THEN TRUE
            ELSE Visible(V, q) /\ ~PhoneUnder(V.X.ep, q, h, NHeads) /\ f = V.X.ef[q]
         /\ ~(V.X.ep[h] = q /\ (q # Nil \/ V.X.ef[h] = f))
         /\ PhoneStep(<<MoveOp(h, q, f)>>)
    \/ \E h \in Heads, q \in Heads \cup {Nil}, f \in Files :
         /\ h \notin UsedIds
         /\ IF q = Nil THEN TRUE ELSE Visible(V, q) /\ f = V.X.ef[q]
         /\ PhoneStep(<<CreateOp(h, Heading(f, q, "a", FALSE))>>)

EmacsAction(e) ==
    \/ \E h \in Heads, v \in Vals : EditVal(e, h, v)
    \/ \E h \in Heads : ToggleArchive(e, h)
    \/ \E h \in Heads, f \in Files, q \in Heads \cup {Nil} : Refile(e, h, f, q)
    \/ \E h \in Heads : Delete(e, h)
    \/ \E h \in Heads, f \in Files, q \in Heads \cup {Nil} : Add(e, h, f, q)
    \/ \E f \in Files : Save(e, f)
    \/ Sync(e)

Next ==
    /\ problem = ""
    /\ \/ \E e \in Emacs : EmacsAction(e)
       \/ PhoneAction
       \/ \E d, w \in Writers : Deliver(d, w)

Spec == Init /\ [][Next]_vars

=============================================================================
