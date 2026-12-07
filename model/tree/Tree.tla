---- MODULE Tree ----
(***************************************************************************)
(* Design model of how devices compute the outline from `parent` events    *)
(* (docs/DESIGN.md section 4, "Loops"), before any code.                   *)
(*                                                                         *)
(* Every task starts with a creation event: task 2 under task 1, the      *)
(* others under the root (0), so a creation can be part of a loop. A device *)
(* moves a task by making a `parent` event that replaces the candidates it *)
(* shows; it never moves a task under its own descendant in the outline it *)
(* shows. Devices exchange events through a store that only grows.         *)
(*                                                                         *)
(* The outline a device shows is computed from its events alone:           *)
(*  1. each task's parent is its picked candidate (latest `at`, then id);  *)
(*  2. while the parents form a loop, the newest `parent` event in a loop  *)
(*     that replaces something is set aside, and its task takes the value  *)
(*     that event replaced (the picked one of them) instead.               *)
(* An event's id is also its `at`: edits are numbered in time order.       *)
(*                                                                         *)
(* Variant picks the design or a broken variant, to show each rule fails:  *)
(*  "design"       the rule above                                          *)
(*  "no-resolve"   step 2 is left out                                      *)
(*  "prefer-own"   step 2 sets aside the newest event of the device        *)
(*                 itself, if one is in the loop                           *)
(*  "oldest"       step 2 sets aside the oldest event instead, which may   *)
(*                 be a creation                                           *)
(*  "move-replaces-nothing"  a move replaces no candidate, so a loop can   *)
(*                 consist of events that replace nothing                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS Tasks, Devices, MaxMoves, Variant

Root == 0
FirstParent(t) == IF t = 2 THEN 1 ELSE Root
Creations == {[id |-> t, task |-> t, parent |-> FirstParent(t), replaces |-> {}, dev |-> "init"] : t \in Tasks}

VARIABLES known, store, next
vars == <<known, store, next>>

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Ids(K) == {e.id : e \in K}
ById(K, i) == CHOOSE e \in K : e.id = i

Cands(K, t) == {e \in K : e.task = t /\ ~\E o \in K : e.id \in o.replaces}
Pick(S) == CHOOSE e \in S : \A o \in S : e.id >= o.id

\* P maps each task to the event that gives its parent.
Up(P, t) == P[t].parent
RECURSIVE Reach(_, _, _)
\* The tasks met going up from t, at most n steps.
Reach(P, t, n) == IF n = 0 \/ t = Root THEN {} ELSE {t} \cup Reach(P, Up(P, t), n - 1)
OnLoop(P, t) == t \in Reach(P, Up(P, t), Cardinality(Tasks))
LoopTasks(P) == {t \in Tasks : OnLoop(P, t)}

\* The event step 2 sets aside, for device d, among the loop events.
Aside(P, d) ==
  LET loop == {P[t] : t \in LoopTasks(P)}
      movable == {e \in loop : e.replaces # {}}
      own == {e \in movable : e.dev = d}
  IN CASE Variant = "oldest" -> CHOOSE e \in loop : e.id = Min(Ids(loop))
       [] Variant = "prefer-own" /\ own # {} -> CHOOSE e \in own : e.id = Max(Ids(own))
       [] OTHER -> IF movable = {} THEN CHOOSE e \in loop : TRUE
                   ELSE CHOOSE e \in movable : e.id = Max(Ids(movable))

\* What the set-aside event e replaced, as picked from K.
Before(K, e) == Pick({o \in K : o.id \in e.replaces})

RECURSIVE Resolve(_, _, _, _)
Resolve(K, P, d, n) ==
  IF n = 0 \/ LoopTasks(P) = {} \/ Variant = "no-resolve" THEN P
  ELSE LET e == Aside(P, d)
       IN IF e.replaces = {} THEN P
          ELSE Resolve(K, [P EXCEPT ![e.task] = Before(K, e)], d, n - 1)

Outline(K, d) == Resolve(K, [t \in Tasks |-> Pick(Cands(K, t))], d, Cardinality(K))
Shown(d) == [t \in Tasks |-> Outline(known[d], d)[t].parent]

Init ==
  /\ known = [d \in Devices |-> Creations]
  /\ store = Creations
  /\ next = Cardinality(Tasks) + 1

\* A user moves task t under p (a task or the root) on device d.
Moves(d, t, p) ==
  /\ next <= Cardinality(Tasks) + MaxMoves
  /\ p # t
  /\ p # Shown(d)[t]
  /\ p = Root \/ t \notin Reach(Outline(known[d], d), p, Cardinality(Tasks))
  /\ LET e == [id |-> next, task |-> t, parent |-> p,
               replaces |-> IF Variant = "move-replaces-nothing" THEN {} ELSE Ids(Cands(known[d], t)), dev |-> d]
     IN known' = [known EXCEPT ![d] = @ \cup {e}]
  /\ next' = next + 1
  /\ UNCHANGED store

Pushes(d) ==
  /\ ~(known[d] \subseteq store)
  /\ store' = store \cup known[d]
  /\ UNCHANGED <<known, next>>

Pulls(d) ==
  /\ ~(store \subseteq known[d])
  /\ known' = [known EXCEPT ![d] = @ \cup store]
  /\ UNCHANGED <<store, next>>

Settled ==
  /\ next > Cardinality(Tasks) + MaxMoves
  /\ \A d \in Devices : known[d] = store
Done == Settled /\ UNCHANGED vars

Next ==
  \/ \E d \in Devices, t \in Tasks, p \in Tasks \cup {Root} : Moves(d, t, p)
  \/ \E d \in Devices : Pushes(d)
  \/ \E d \in Devices : Pulls(d)
  \/ Done

Spec == Init /\ [][Next]_vars /\ \A d \in Devices : WF_vars(Pushes(d)) /\ WF_vars(Pulls(d))

(***************************************************************************)
(* Rules                                                                   *)
(***************************************************************************)

\* Every device's outline has no loop: every task reaches the root.
NoLoop ==
  \A d \in Devices : LoopTasks(Outline(known[d], d)) = {}

\* Breaking a loop never needs to undo a task's creation.
OnlyMovesSetAside ==
  \A d \in Devices :
    LET P0 == [t \in Tasks |-> Pick(Cands(known[d], t))]
    IN LoopTasks(P0) # {} => \E e \in {P0[t] : t \in LoopTasks(P0)} : e.replaces # {}

\* Two devices that hold the same events show the same outline.
SameEventsSameOutline ==
  \A a, b \in Devices : known[a] = known[b] => Shown(a) = Shown(b)

\* Once moves stop and devices keep syncing, every device shows the same outline.
EventuallyAgree ==
  <>[](\A a, b \in Devices : Shown(a) = Shown(b))
====
