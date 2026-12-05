---- MODULE Sync ----
(***************************************************************************)
(* Design model of org-tasksync's sync (docs/VISION.md), before any code.  *)
(*                                                                         *)
(* One field of one task (e.g. its title). Each user edit writes a new,    *)
(* unique value; a value is named by the number of the edit that wrote it, *)
(* and 0 is the value the task started with.                               *)
(*                                                                         *)
(* Design under check:                                                     *)
(*  - Every device keeps a set of events. An event is one field edit and   *)
(*    names the value it replaced (`base`).                                *)
(*  - The shared store has one append-only log per device; only that       *)
(*    device writes it. Push copies the device's own events there; pull    *)
(*    adds every log's events to the device's set.                         *)
(*  - The shown value is the newest event no other event replaced (a       *)
(*    "head"), ordered by Lamport clock, then device number. Other heads   *)
(*    are concurrent edits that lost; they stay in the log as conflicts.   *)
(*  - iPhone: the app shows the winner; an edit makes an event at once.    *)
(*  - Emacs: the user edits the org file. Import turns a changed file into *)
(*    an event whose base is the value last written into the file          *)
(*    (`snap`). Materialize writes the winner into the file, and only      *)
(*    when the file holds no unimported edit.                              *)
(*                                                                         *)
(* No online/offline flag: a device that is offline simply takes no push   *)
(* or pull steps, and TLC explores every such order.                       *)
(*                                                                         *)
(* Variant picks the design or a broken variant, to show each rule fails:  *)
(*  "design"                the design above                               *)
(*  "materialize-unguarded" Emacs writes into the file even when it holds  *)
(*                          an unimported edit                             *)
(*  "base-latest"           an Emacs edit claims to replace the newest     *)
(*                          value the device knows, not the one the user   *)
(*                          saw                                            *)
(*  "one-shared-file"       one shared file instead of a log per device:   *)
(*                          push overwrites it, pull replaces local state  *)
(*  "prefer-own-on-tie"     on equal clocks a device picks its own edit,   *)
(*                          not the higher device number                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS Emacs, Phones, MaxEdits, Variant

Devices == Emacs \cup Phones
Origin == [id |-> 0, base |-> -1, saw |-> -1, lam |-> 0, dev |-> 0]

VARIABLES
  known,     \* device -> set of events it holds
  store,     \* device -> that device's log in the shared store
             \*   ("one-shared-file": every entry holds the same one file)
  file,      \* Emacs device -> value in its org file
  snap,      \* Emacs device -> value sync last wrote into / read from the file
  next,      \* number of the next edit
  \* ghost variables: what the user did, for the rules only
  written,   \* every value a user wrote
  typedOver, \* values a user overwrote in an org file before import
  sawFirst   \* Emacs device -> value on screen when the user began the
             \*   pending edit, -1 if none pending
vars == <<known, store, file, snap, next, written, typedOver, sawFirst>>

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Ids(K) == {e.id : e \in K}
\* Is event a newer than b, as device d ranks them?
Better(a, b, d) ==
  \/ a.lam > b.lam
  \/ /\ a.lam = b.lam
     /\ IF Variant = "prefer-own-on-tie" /\ d \in {a.dev, b.dev}
        THEN a.dev = d
        ELSE a.dev > b.dev
Heads(K) == {e \in K : ~\E o \in K : o.base = e.id}
\* The value device d shows when it holds the events K.
Winner(K, d) == CHOOSE e \in Heads(K) : \A o \in Heads(K) : o = e \/ Better(e, o, d)
Clock(d) == 1 + Max({e.lam : e \in known[d]})
Shown(d) == IF d \in Emacs THEN file[d] ELSE Winner(known[d], d).id
AllEvents == UNION {known[d] : d \in Devices}
SharedEvents == UNION {store[d] : d \in Devices}

Init ==
  /\ known = [d \in Devices |-> {Origin}]
  /\ store = [d \in Devices |-> IF Variant = "one-shared-file" THEN {Origin} ELSE {}]
  /\ file = [d \in Emacs |-> 0]
  /\ snap = [d \in Emacs |-> 0]
  /\ next = 1
  /\ written = {}
  /\ typedOver = {}
  /\ sawFirst = [d \in Emacs |-> -1]

\* The user types a new value into the org file and saves it.
EmacsUserEdits(d) ==
  /\ next <= MaxEdits
  /\ file' = [file EXCEPT ![d] = next]
  /\ typedOver' = typedOver \cup {file[d]}
  /\ sawFirst' = IF sawFirst[d] = -1 THEN [sawFirst EXCEPT ![d] = file[d]] ELSE sawFirst
  /\ written' = written \cup {next}
  /\ next' = next + 1
  /\ UNCHANGED <<known, store, snap>>

\* Sync reads the changed org file and records the edit as an event.
EmacsImports(d) ==
  /\ file[d] # snap[d]
  /\ LET base == IF Variant = "base-latest" THEN Winner(known[d], d).id ELSE snap[d]
         e == [id |-> file[d], base |-> base, saw |-> sawFirst[d], lam |-> Clock(d), dev |-> d]
     IN known' = [known EXCEPT ![d] = @ \cup {e}]
  /\ snap' = [snap EXCEPT ![d] = file[d]]
  /\ sawFirst' = [sawFirst EXCEPT ![d] = -1]
  /\ UNCHANGED <<store, file, next, written, typedOver>>

\* Sync writes the winning value into the org file.
EmacsMaterializes(d) ==
  /\ Variant = "materialize-unguarded" \/ file[d] = snap[d]
  /\ Winner(known[d], d).id # snap[d]
  /\ file' = [file EXCEPT ![d] = Winner(known[d], d).id]
  /\ snap' = [snap EXCEPT ![d] = Winner(known[d], d).id]
  /\ sawFirst' = [sawFirst EXCEPT ![d] = -1]
  /\ UNCHANGED <<known, store, next, written, typedOver>>

\* The user edits the task in the iPhone app.
PhoneUserEdits(d) ==
  /\ next <= MaxEdits
  /\ LET w == Winner(known[d], d).id
         e == [id |-> next, base |-> w, saw |-> w, lam |-> Clock(d), dev |-> d]
     IN known' = [known EXCEPT ![d] = @ \cup {e}]
  /\ written' = written \cup {next}
  /\ next' = next + 1
  /\ UNCHANGED <<store, file, snap, typedOver, sawFirst>>

Pushes(d) ==
  IF Variant = "one-shared-file"
  THEN /\ store[d] # known[d]
       /\ store' = [x \in Devices |-> known[d]]
       /\ UNCHANGED <<known, file, snap, next, written, typedOver, sawFirst>>
  ELSE /\ store[d] # {e \in known[d] : e.dev = d}
       /\ store' = [store EXCEPT ![d] = {e \in known[d] : e.dev = d}]
       /\ UNCHANGED <<known, file, snap, next, written, typedOver, sawFirst>>

Pulls(d) ==
  IF Variant = "one-shared-file"
  THEN /\ known[d] # store[d]
       /\ known' = [known EXCEPT ![d] = store[d]]
       /\ UNCHANGED <<store, file, snap, next, written, typedOver, sawFirst>>
  ELSE /\ ~(SharedEvents \subseteq known[d])
       /\ known' = [known EXCEPT ![d] = @ \cup SharedEvents]
       /\ UNCHANGED <<store, file, snap, next, written, typedOver, sawFirst>>

\* Every edit made, sent, received and shown everywhere.
Settled ==
  /\ next > MaxEdits
  /\ \A d \in Devices : known[d] = AllEvents
  /\ \A d \in Emacs : file[d] = snap[d] /\ snap[d] = Winner(AllEvents, d).id
SyncDone == Settled /\ UNCHANGED vars

Next ==
  \/ \E d \in Emacs : EmacsUserEdits(d)
  \/ \E d \in Emacs : EmacsImports(d)
  \/ \E d \in Emacs : EmacsMaterializes(d)
  \/ \E d \in Phones : PhoneUserEdits(d)
  \/ \E d \in Devices : Pushes(d)
  \/ \E d \in Devices : Pulls(d)
  \/ SyncDone

Fairness ==
  \A d \in Devices :
    /\ WF_vars(Pushes(d)) /\ WF_vars(Pulls(d))
    /\ (d \in Emacs => WF_vars(EmacsImports(d)) /\ WF_vars(EmacsMaterializes(d)))

Spec == Init /\ [][Next]_vars /\ Fairness

(***************************************************************************)
(* Rules                                                                   *)
(***************************************************************************)

\* A value a user typed is never dropped: it is still in an org file, or it
\* is in some device's events, or the user typed over it themselves.
NoLostTyping ==
  \A v \in written :
    \/ v \in typedOver
    \/ \E d \in Emacs : file[d] = v
    \/ v \in Ids(AllEvents)

\* An edit replaces only the value its user saw. Any other value it meets
\* is a concurrent edit, which stays a head (a kept conflict).
NoSilentOverwrite ==
  \A e, o \in AllEvents : o.base = e.id => o.saw = e.id

\* Once the users stop and devices keep syncing, every screen ends up
\* showing the same value.
EventuallyAgree ==
  <>[](\A a, b \in Devices : Shown(a) = Shown(b))
====
