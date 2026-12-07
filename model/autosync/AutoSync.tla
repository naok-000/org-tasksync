---- MODULE AutoSync ----
(***************************************************************************)
(* Design model of background sync in Emacs (docs/EMACS.md, unit 9).      *)
(*                                                                         *)
(* One field of one task in one org file, one Emacs device and one        *)
(* iPhone. Each user edit writes a new, unique value; 0 is the value the  *)
(* task started with.                                                      *)
(*                                                                         *)
(* In Emacs the user types into a buffer and saves it to disk. A sync     *)
(* runs in three steps, and the user can type and save between them:      *)
(*  - Read: if the buffer has no unsaved changes, import the file against *)
(*    the base, the value the file's version shows, and remember what the *)
(*    file held. A file with unsaved changes sits out the sync.           *)
(*  - Send: in the background, add the imported event to the store and    *)
(*    fetch. Sending is one step; it may fail and keep nothing.           *)
(*  - Write: only if the file still holds what Read saw and the buffer    *)
(*    has no unsaved changes, write the value the clone's events show and *)
(*    move the file's version to the clone's. The :CONFLICT: drawer then  *)
(*    shows every other candidate.                                        *)
(* Only one sync runs at a time. Emacs may quit between Send and Write.   *)
(*                                                                         *)
(* When Write is refused, the file keeps its old version although the     *)
(* store already has the edit. The design then lets the next Read build   *)
(* on this device's own events: an event of this device that replaces     *)
(* exactly the base's candidates was made from this file, so the base     *)
(* moves on to it.                                                         *)
(*                                                                         *)
(* Variant picks the design or a broken variant, to show each rule fails: *)
(*  "design"         the design above                                     *)
(*  "write-unsaved"  Write checks only the file on disk, not the buffer   *)
(*  "stale-base"     Read always builds on the file's version             *)
(*  "no-drawer"      Write shows only the value it writes, not the other  *)
(*                   candidates, so the user never sees them              *)
(*  "write-after-send"  Write is refused unless the sync sent something   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS MaxEdits, Variant

Origin == [id |-> 0, val |-> 0, replaces |-> {}, saw |-> {}, dev |-> "phone"]

VARIABLES
  store,    \* set of events in the shared store
  phone,    \* set of events the iPhone holds
  clone,    \* set of events in Emacs's clone of the store
  buffer,   \* value in the Emacs buffer
  disk,     \* value in the org file on disk; buffer # disk means unsaved
  version,  \* set of events the store held at the file's version
  phase,    \* "idle", "sending" or "writing"
  job,      \* what Read took: [ev |-> events to add, read |-> disk value or -1]
  nextVal,  \* value of the next user edit
  nextId,   \* id of the next event; ids are in the order events were made
  \* ghost variables, for the rules only
  written,   \* every value a user wrote
  typedOver, \* values the Emacs user replaced in the buffer
  seen       \* every value the Emacs buffer has shown
vars == <<store, phone, clone, buffer, disk, version, phase, job,
          nextVal, nextId, written, typedOver, seen>>

Ids(K) == {e.id : e \in K}
Vals(K) == {e.val : e \in K}
Candidates(K) == {e \in K : ~\E o \in K : e.id \in o.replaces}
\* The candidate shown first: the latest event.
Shown(K) == CHOOSE e \in Candidates(K) : \A o \in Candidates(K) : e.id >= o.id
AllEvents == store \cup phone \cup clone

\* The base Read builds on: the candidates' ids and the value shown.
RECURSIVE Advance(_)
Advance(B) ==
  IF \E e \in clone : e.dev = "emacs" /\ e.replaces = B
  THEN Advance({(CHOOSE e \in clone : e.dev = "emacs" /\ e.replaces = B).id})
  ELSE B
BaseIds == IF Variant = "stale-base" THEN Ids(Candidates(version))
           ELSE Advance(Ids(Candidates(version)))
BaseVal == IF BaseIds = Ids(Candidates(version)) THEN Shown(version).val
           ELSE (CHOOSE e \in clone : e.id \in BaseIds).val

Init ==
  /\ store = {Origin}
  /\ phone = {Origin}
  /\ clone = {Origin}
  /\ buffer = 0
  /\ disk = 0
  /\ version = {Origin}
  /\ phase = "idle"
  /\ job = [ev |-> {}, read |-> -1]
  /\ nextVal = 1
  /\ nextId = 1
  /\ written = {}
  /\ typedOver = {}
  /\ seen = {0}

\* The user types a new value into the buffer.
EmacsUserTypes ==
  /\ nextVal <= MaxEdits
  /\ buffer' = nextVal
  /\ typedOver' = typedOver \cup {buffer}
  /\ seen' = seen \cup {nextVal}
  /\ written' = written \cup {nextVal}
  /\ nextVal' = nextVal + 1
  /\ UNCHANGED <<store, phone, clone, disk, version, phase, job, nextId>>

\* The user saves the buffer.
EmacsUserSaves ==
  /\ buffer # disk
  /\ disk' = buffer
  /\ UNCHANGED <<store, phone, clone, buffer, version, phase, job,
                 nextVal, nextId, written, typedOver, seen>>

\* A trigger starts a sync, which reads the file if it has no unsaved changes.
SyncReads ==
  /\ phase = "idle"
  /\ phase' = "sending"
  /\ job' = IF buffer # disk THEN [ev |-> {}, read |-> -1]
            ELSE [ev |-> IF disk = BaseVal THEN {}
                         ELSE {[val |-> disk, replaces |-> BaseIds, saw |-> seen, dev |-> "emacs"]},
                  read |-> disk]
  /\ UNCHANGED <<store, phone, clone, buffer, disk, version,
                 nextVal, nextId, written, typedOver, seen>>

\* The background send adds the read edit to the store and fetches.
SyncSends ==
  /\ phase = "sending"
  /\ LET new == {[id |-> nextId, val |-> e.val, replaces |-> e.replaces,
                  saw |-> e.saw, dev |-> e.dev] : e \in job.ev}
     IN /\ store' = store \cup new
        /\ clone' = store \cup new
        /\ nextId' = nextId + Cardinality(new)
  /\ phase' = "writing"
  /\ UNCHANGED <<phone, buffer, disk, version, job, nextVal, written, typedOver, seen>>

\* The send fails, for example offline, and keeps nothing.
SyncSendFails ==
  /\ phase = "sending"
  /\ phase' = "idle"
  /\ UNCHANGED <<store, phone, clone, buffer, disk, version, job,
                 nextVal, nextId, written, typedOver, seen>>

\* The sync writes the clone's value, if the file is as Read left it.
SyncWrites ==
  /\ phase = "writing"
  /\ IF /\ job.read # -1
        /\ (Variant = "write-after-send" => job.ev # {})
        /\ disk = job.read
        /\ Variant = "write-unsaved" \/ buffer = disk
     THEN /\ buffer' = Shown(clone).val
          /\ disk' = Shown(clone).val
          /\ version' = clone
          \* The :CONFLICT: drawer shows every other candidate.
          /\ seen' = IF Variant = "no-drawer" THEN seen \cup {Shown(clone).val} ELSE seen \cup Vals(Candidates(clone))
     ELSE UNCHANGED <<buffer, disk, version, seen>>
  /\ phase' = "idle"
  /\ UNCHANGED <<store, phone, clone, job, nextVal, nextId, written, typedOver>>

\* Emacs quits, or the sync is stopped, after the send and before the write.
\* The clone keeps what was sent.
SyncStops ==
  /\ phase = "writing"
  /\ phase' = "idle"
  /\ UNCHANGED <<store, phone, clone, buffer, disk, version, job,
                 nextVal, nextId, written, typedOver, seen>>

\* The user edits the task in the iPhone app, which shows every candidate.
PhoneUserEdits ==
  /\ nextVal <= MaxEdits
  /\ LET c == Candidates(phone)
     IN phone' = phone \cup {[id |-> nextId, val |-> nextVal, replaces |-> Ids(c),
                              saw |-> Vals(c), dev |-> "phone"]}
  /\ written' = written \cup {nextVal}
  /\ nextVal' = nextVal + 1
  /\ nextId' = nextId + 1
  /\ UNCHANGED <<store, clone, buffer, disk, version, phase, job, typedOver, seen>>

PhonePushes ==
  /\ ~(phone \subseteq store)
  /\ store' = store \cup phone
  /\ UNCHANGED <<phone, clone, buffer, disk, version, phase, job,
                 nextVal, nextId, written, typedOver, seen>>

PhonePulls ==
  /\ ~(store \subseteq phone)
  /\ phone' = phone \cup store
  /\ UNCHANGED <<store, clone, buffer, disk, version, phase, job,
                 nextVal, nextId, written, typedOver, seen>>

Next ==
  \/ EmacsUserTypes \/ EmacsUserSaves
  \/ SyncReads \/ SyncSends \/ SyncSendFails \/ SyncWrites \/ SyncStops
  \/ PhoneUserEdits \/ PhonePushes \/ PhonePulls

\* The user saves eventually, a trigger keeps coming, and the network
\* works now and then, and Emacs does not quit before every write.
Fairness ==
  /\ WF_vars(EmacsUserSaves)
  /\ WF_vars(SyncReads) /\ SF_vars(SyncSends) /\ SF_vars(SyncWrites)
  /\ WF_vars(PhonePushes) /\ WF_vars(PhonePulls)

Spec == Init /\ [][Next]_vars /\ Fairness
SpecWF == Init /\ [][Next]_vars /\ WF_vars(EmacsUserSaves) /\ WF_vars(SyncReads) /\ WF_vars(SyncSends) /\ WF_vars(SyncWrites) /\ WF_vars(PhonePushes) /\ WF_vars(PhonePulls)

(***************************************************************************)
(* Rules                                                                   *)
(***************************************************************************)

\* Nothing a user types is lost, unless they type over it themselves.
NoLostTyping ==
  \A v \in written :
    v \in typedOver \/ v = buffer \/ v = disk \/ v \in Vals(AllEvents)

\* An edit replaces only values its user saw.
NoSilentOverwrite ==
  \A e, o \in AllEvents : e.id \in o.replaces => e.val \in o.saw

\* The Emacs user's own edits never show as a conflict with each other.
NoSelfConflict ==
  \A a, b \in Candidates(AllEvents) : a.dev = "emacs" /\ b.dev = "emacs" => a = b

\* Each edit is sent once.
NoDuplicate ==
  \A a, b \in AllEvents : a.val = b.val => a = b

\* Once the users stop, Emacs and the iPhone end up showing the same value.
EventuallyAgree ==
  <>[](buffer = disk /\ buffer = Shown(phone).val /\ phone = store)

\* Bound for the broken variants, whose events can repeat without end.
Bounded == nextId <= MaxEdits + 3
====
