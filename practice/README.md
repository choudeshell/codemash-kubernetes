# Practice

The labs teach you the signatures. This is where you find out if they stuck.

There's a lot here on purpose: 72 broken things, sorted by how much they'll hurt. Every one was run on the workshop cluster, and the output in each README is what the cluster actually printed. Your pod names and IPs will be different. The errors won't.

| Folder | How many | Time each | What it's like |
|---|---|---|---|
| [quick/](quick/) | 25 | 5 min | The practice round. A random broken workload, no story, no hints. Find it with the first five minutes. |
| [easy/](easy/) | 20 | 10–15 min | One cause. One command shows it to you, if you pick the right one. |
| [medium/](medium/) | 18 | 20–25 min | The cause lives somewhere else: a policy, a quota, a default somebody injected, the node itself. |
| [extreme/](extreme/) | 9 | ~45 min | Distributed-systems failures. Stampedes, cascades, poison messages, duplicate charges. Every pod says Running. |

A few of these graduated into the workshop itself: NetworkPolicy ([Lab 07](../labs/07-network-policy/)), CPU throttling ([Lab 08](../labs/08-cpu-throttle/)), and the retry storm ([Lab 10](../labs/10-retry-storm/)).

## Quick round

```bash
./scripts/practice.sh            # one at random          Windows: .\scripts\practice.ps1
./scripts/practice.sh 17         # a specific one                  .\scripts\practice.ps1 17
./scripts/practice.sh --chaos    # six at once                     .\scripts\practice.ps1 -Chaos
./scripts/practice.sh --reveal   # which one did I get?            .\scripts\practice.ps1 -Reveal
```

Write your answer down before you reveal. Then check [quick/ANSWERS.md](quick/ANSWERS.md).

## Easy, medium, extreme

Each exercise has its own folder and its own namespace (`practice-e07`, `practice-m12`, and so on), so you can run a few at once and clean up with one command.

1. Read the story. Guess what you'll see before you run anything.
2. `kubectl apply -f practice/<tier>/<exercise>/broken.yaml` (extreme ones use `app.yaml`).
3. Investigate with the commands in the README. Don't open "What you should find" until you have a theory.
4. Apply `fixed.yaml`. Make sure it's actually healthy.
5. `kubectl delete namespace practice-<id>`, or `./setup/reset.sh` to clear everything.

Extreme ones generate real load. Run one at a time on a laptop.

## Doing this with your team

One exercise per sprint retro works. 25 minutes:

- 5 minutes: read the story out loud, apply it, everybody guesses what `get pods` will say.
- 12 minutes: investigate. The person who has debugged the fewest clusters drives.
- 5 minutes: somebody reads the line that gave it away and explains it.
- 3 minutes: fix it, one sentence on what you learned.

Extreme ones need the full 45. Make it a lunch and learn.
