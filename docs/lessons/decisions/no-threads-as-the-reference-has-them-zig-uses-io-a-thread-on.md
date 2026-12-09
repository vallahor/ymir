# Threads are strategic: a whole job on its own thread for a real gain; the design allows the move

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main reported idle thread counts against the reference (31 -> 11, reference 9) and first recorded the user's note as
"no threads, Io only". The user corrected that reading the same day.

## Cause

User, 2026-11-26: "o objetivo eh sim ter threads e conseguir usar o maximo delas, o problema acontece eh que quando
estamos fazendo o uso de todas, podemos deixar mais lendo os testes e atrasar eles. entao as threads devem ser de uso
estrategico pra ganhos reais, porem o design do codigo ainda precisa em volta disso, pra transicao ainda ser rapida e
facil. por exemplo, quando vai se conectar com agente ou subir um runner, nao precisa ser concorrente, se pode subir
uma thread pra ir fazendo todo o trampo, enquanto outra thread ou main faz outra coisa".

## Fix

- Threads are wanted. Use them where they give a real gain: a whole job (connect to the agent, start a runner, a
  background test run, a scan) runs on its own thread while main or another thread does other work.
- Not everything is concurrent by default: the job itself may be plain sequential code on that thread.
- Do not use every core at once without a reason: when all are busy, tests (and other work) get slower. Keep the
  count bounded and name each thread's job.
- Design the code for the move: a job owns its data, takes its inputs by value or handle and gives its result at one
  point, so it can go onto a thread, or off it, with a small change.
- A thread that is claimed as a gain has a measurement (reference, Zig before, Zig after).
- Do not tune toward the reference's thread count; a thread of the reference that does a whole job may be kept.
