---- MODULE Sync ----
(***************************************************************************)
(* Design model of org-tasksync's sync (docs/DESIGN.md), before any code.  *)
(*                                                                         *)
(* One field of one task (e.g. its title). Each user edit writes a new,    *)
(* unique value; a value is named by the number of the edit that wrote it, *)
(* and 0 is the value the task started with. Edits are numbered in the     *)
(* order the user typed them, so the number also stands for the edit's     *)
(* time (`at`). Wrong device clocks are not modelled.                      *)
(*                                                                         *)
(* Design under check:                                                     *)
(*  - Every device keeps a set of events. An event is one field edit and   *)
(*    lists the values it replaced (`replaces`).                           *)
(*  - The shared store is a set of events that only grows. Push adds the   *)
(*    device's events to it; pull adds its events to the device's set.     *)
(*  - Candidates are events that no event replaces. One candidate is shown *)
(*    as is; several are a conflict, and the latest edit is shown first.   *)
(*  - iPhone: the app shows every candidate; an edit replaces them all and *)
(*    becomes an event at once.                                            *)
(*  - Emacs keeps no events of its own (DESIGN section 6): the store and   *)
(*    the org file are the only sources of truth. The org file shows one   *)
(*    value and names the store version it was written from; `snap` is    *)
(*    the value that version shows. Import turns a changed file into an    *)
(*    event replacing `snap` and counts only if the store accepts it, in   *)
(*    one step. Export writes the value shown by the store's events and    *)
(*    moves `snap` with it, only when the file holds no unimported edit.   *)
(*                                                                         *)
(* No online/offline flag: a device that is offline simply takes no push   *)
(* or pull steps, and TLC explores every such order.                       *)
(*                                                                         *)
(* Variant picks the design or a broken variant, to show each rule fails:  *)
(*  "design"                the design above                               *)
(*  "export-unguarded"      export writes into the file even when it holds *)
(*                          an unimported edit                             *)
(*  "advance-unwritten"     when export may not write the file, it still   *)
(*                          moves the file's version forward               *)
(*  "replaces-latest"       an Emacs edit replaces the value the device    *)
(*                          shows now, not the one the user saw            *)
(*  "replace-not-add"       the store and the device replace each other's  *)
(*                          events instead of adding to them, like one     *)
(*                          shared file that each device overwrites        *)
(*  "prefer-own"            each device shows its own edit first in a      *)
(*                          conflict                                       *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS Emacs, Phones, MaxEdits, Variant

Devices == Emacs \cup Phones
Origin == [id |-> 0, replaces |-> {}, saw |-> {}, dev |-> 0]

VARIABLES
  known,     \* device -> set of events it holds
  store,     \* set of events in the shared store
  file,      \* Emacs device -> value in its org file
  snap,      \* Emacs device -> value sync last wrote into / read from the file
  next,      \* number of the next edit
  \* ghost variables: what the user did, for the rules only
  written,   \* every value a user wrote
  typedOver, \* values a user overwrote in an org file before import
  sawFirst   \* Emacs device -> value on screen when the user began the
             \*   pending edit, -1 if none pending
vars == <<known, store, file, snap, next, written, typedOver, sawFirst>>

Ids(K) == {e.id : e \in K}
Candidates(K) == {e \in K : ~\E o \in K : e.id \in o.replaces}
\* Does device d show event a before event b? The id is the edit's time.
First(a, b, d) ==
  IF Variant = "prefer-own" /\ d \in {a.dev, b.dev} /\ a.dev # b.dev
  THEN a.dev = d
  ELSE a.id > b.id
\* The candidate device d shows first when it holds the events K.
Shown1(K, d) == CHOOSE e \in Candidates(K) : \A o \in Candidates(K) : o = e \/ First(e, o, d)
Shown(d) == IF d \in Emacs THEN file[d] ELSE Shown1(known[d], d).id
AllEvents == store \cup UNION {known[d] : d \in Phones}

Init ==
  /\ known = [d \in Devices |-> {Origin}]
  /\ store = {Origin}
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

\* Sync reads the changed org file and adds the edit to the store, in one
\* step: if the store does not accept it, nothing changes (a stutter).
EmacsImportsAndPushes(d) ==
  /\ file[d] # snap[d]
  /\ LET r == IF Variant = "replaces-latest" THEN {Shown1(store, d).id} ELSE {snap[d]}
         e == [id |-> file[d], replaces |-> r, saw |-> {sawFirst[d]}, dev |-> d]
     IN store' = store \cup {e}
  /\ snap' = [snap EXCEPT ![d] = file[d]]
  /\ sawFirst' = [sawFirst EXCEPT ![d] = -1]
  /\ UNCHANGED <<known, file, next, written, typedOver>>

\* Sync pulls the store and writes the value shown first into the org file,
\* moving the file's version with it.
EmacsExports(d) ==
  /\ Shown1(store, d).id # snap[d]
  /\ IF Variant = "export-unguarded" \/ file[d] = snap[d]
     THEN /\ file' = [file EXCEPT ![d] = Shown1(store, d).id]
          /\ sawFirst' = [sawFirst EXCEPT ![d] = -1]
     ELSE /\ Variant = "advance-unwritten"
          /\ UNCHANGED <<file, sawFirst>>
  /\ snap' = [snap EXCEPT ![d] = Shown1(store, d).id]
  /\ UNCHANGED <<known, store, next, written, typedOver>>

\* The user edits the task in the iPhone app, which shows every candidate.
PhoneUserEdits(d) ==
  /\ next <= MaxEdits
  /\ LET c == Ids(Candidates(known[d]))
         e == [id |-> next, replaces |-> c, saw |-> c, dev |-> d]
     IN known' = [known EXCEPT ![d] = @ \cup {e}]
  /\ written' = written \cup {next}
  /\ next' = next + 1
  /\ UNCHANGED <<store, file, snap, typedOver, sawFirst>>

\* The device sends the store the events it lacks.
Pushes(d) ==
  /\ ~(known[d] \subseteq store)
  /\ store' = IF Variant = "replace-not-add" THEN known[d] ELSE store \cup known[d]
  /\ UNCHANGED <<known, file, snap, next, written, typedOver, sawFirst>>

\* The device fetches the events it lacks from the store.
Pulls(d) ==
  /\ ~(store \subseteq known[d])
  /\ known' = [known EXCEPT ![d] = IF Variant = "replace-not-add" THEN store ELSE @ \cup store]
  /\ UNCHANGED <<store, file, snap, next, written, typedOver, sawFirst>>

\* Every edit made, sent, received and shown everywhere.
Settled ==
  /\ next > MaxEdits
  /\ \A d \in Phones : known[d] = AllEvents
  /\ store = AllEvents
  /\ \A d \in Emacs : file[d] = snap[d] /\ snap[d] = Shown1(AllEvents, d).id
SyncDone == Settled /\ UNCHANGED vars

Next ==
  \/ \E d \in Emacs : EmacsUserEdits(d)
  \/ \E d \in Emacs : EmacsImportsAndPushes(d)
  \/ \E d \in Emacs : EmacsExports(d)
  \/ \E d \in Phones : PhoneUserEdits(d)
  \/ \E d \in Phones : Pushes(d)
  \/ \E d \in Phones : Pulls(d)
  \/ SyncDone

Fairness ==
  /\ \A d \in Phones : WF_vars(Pushes(d)) /\ WF_vars(Pulls(d))
  /\ \A d \in Emacs : WF_vars(EmacsImportsAndPushes(d)) /\ WF_vars(EmacsExports(d))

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

\* An edit replaces only values its user saw. Any other value stays a
\* candidate, that is, a kept conflict.
NoSilentOverwrite ==
  \A e, o \in AllEvents : e.id \in o.replaces => e.id \in o.saw

\* Once the users stop and devices keep syncing, every screen ends up
\* showing the same value.
EventuallyAgree ==
  <>[](\A a, b \in Devices : Shown(a) = Shown(b))
====
