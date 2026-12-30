# Practice

Once you've worked through the labs, these exercises are a good way to see how much of it stuck.

There are 72 of them, grouped roughly by difficulty. Every one has been run on the workshop cluster, and the output in the READMEs is copied from those runs. Your pod names and IPs will be different, but the errors should match.

| Folder | How many | Time each | What it's like |
|---|---|---|---|
| [quick/](quick/) | 25 | 5 min | Used in the workshop's practice round. You get a random broken workload with no story or hints, and use the first-five-minutes steps to find the problem. |
| [easy/](easy/) | 20 | 10–15 min | There's a single cause, and the right command will show it to you. |
| [medium/](medium/) | 18 | 20–25 min | The cause is usually somewhere other than the pod you're looking at, like a policy, a quota, an injected default, or the node. |
| [extreme/](extreme/) | 9 | ~45 min | Distributed-systems problems like cache stampedes, cascading failures, poison messages, and duplicate charges. The pods can all say `Running` while the system is broken. |

A few exercises that started here are now workshop labs: NetworkPolicy ([Lab 07](../labs/07-network-policy/)), CPU throttling ([Lab 08](../labs/08-cpu-throttle/)), and the retry storm ([Lab 10](../labs/10-retry-storm/)).

## Quick round

```bash
./scripts/practice.sh            # one at random          Windows: .\scripts\practice.ps1
./scripts/practice.sh 17         # a specific one                  .\scripts\practice.ps1 17
./scripts/practice.sh --chaos    # six at once                     .\scripts\practice.ps1 -Chaos
./scripts/practice.sh --reveal   # which one did I get?            .\scripts\practice.ps1 -Reveal
```

Write down your answer before you use the reveal option, then check it against [quick/ANSWERS.md](quick/ANSWERS.md).

## Easy, medium, extreme

Each exercise has its own folder and its own namespace (`practice-e07`, `practice-m12`, and so on), so you can run a few at once and clean up with one command.

1. Read the story and guess what you'll see before you run anything.
2. `kubectl apply -f practice/<tier>/<exercise>/broken.yaml` (the extreme ones use `app.yaml`). A few exercises need extra files, so check the "Break it" section of the README for the exact command.
3. Investigate using the commands in the README. Try to come up with a theory before you open "What you should find".
4. Apply the fix from the README (usually `fixed.yaml`), then check that everything is actually healthy.
5. Clean up with `kubectl delete namespace practice-<id>`, or run `./setup/reset.sh` to clear everything.

The extreme exercises generate real load, so if you're on a laptop, run them one at a time.

## Doing this with your team

One exercise fits nicely into a sprint retro. For an easy or medium one, plan on about 25 minutes:

- **5 minutes:** Read the story out loud, apply the broken version, and have everyone guess what `get pods` will show.
- **12 minutes:** Investigate together, with whoever has the least debugging experience at the keyboard.
- **5 minutes:** Have someone point out the line that gave it away and explain what it means.
- **3 minutes:** Apply the fix and have everyone share one thing they learned.

The extreme exercises take the full 45 minutes, so they work better as a lunch and learn.
