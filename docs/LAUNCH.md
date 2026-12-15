# Going public

Status 2026-12-15: the repo is public, the release DMG and appcast are reachable, and the README carries the anonymised pictures. What remains is the homepage page: it waits here in `docs/site/` until YC says go, because the homepage repo `seahyc/seahyc.github.io` is public. Never publish on a guess.

## Done

- Repo public; latest release (0.4.1) DMG downloads signed out and the appcast is reachable (checked 2026-12-15).
- README shows the pictures; `docs/images/` holds them and their HTML sources.

## Before publishing the homepage page

1. YC has said go, in this thread or to Chris. Never publish on a guess.
2. `git -C ~/work/src/dragon-leap pull` and check that `docs/images/` has `hero.png`, `how-it-works.png`, `agents.png`, `panels.png`, `panel-light.png`, `panel-dark.png`, `proposal-light.png` and `trouble-light.png`, `tunnel-dark.png`, and that `README.md` shows them.
   Every picture is anonymised: the panel shots come from the app's demo mode (`open -g 'dragonleap://snapshot?dir=/tmp/shots&demo=1'`: made-up exits 家, 公司, 云主机 and a relay 中转站, invented numbers, a documentation ASN), and the compositions in `docs/images/src/` use the same made-up data; `bash docs/images/src/render.sh` redraws them. Never put a plain snapshot (real exits, real latencies) here.
3. Check that the history holds nothing private: `git log -p | grep -iE "password|secret|token|BEGIN .*PRIVATE"` finds only code that handles them by name.

## Publish the page

1. Add the page to the homepage. Commit as `Seah Ying Cong <seahyc@users.noreply.github.com>`:
   ```sh
   cd <clone of seahyc/seahyc.github.io> && git checkout main && git pull
   cp ~/work/src/dragon-leap/docs/site/dragon-leap.md content/projects/dragon-leap.md
   mkdir -p static/images/making/dragonleap
   cp ~/work/src/dragon-leap/docs/images/{hero,how-it-works,agents,panels,panel-light,proposal-light}.png static/images/making/dragonleap/
   python3 scripts/verify-canonical-routes.py   # the slug and alias rules CI checks
   git add content/projects/dragon-leap.md static/images/making/dragonleap
   git commit -m "Making: 龙跳墙 DragonLeap"
   git push
   ```
2. Wait for the Pages deploy (`gh run list -R seahyc/seahyc.github.io -L 1`), then check:
   ```sh
   curl -s -o /dev/null -w "%{http_code}\n" https://seahyingcong.com/making/dragonleap/    # 200
   curl -s https://seahyingcong.com/making/ | grep -c dragonleap                             # 1 or more
   curl -s -o /dev/null -w "%{http_code}\n" https://seahyingcong.com/images/making/dragonleap/hero.png   # 200
   ```
3. Open https://github.com/seahyc/dragon-leap signed out (a private window) and check that the README images load.

## After

Tell YC the two links: https://seahyingcong.com/making/dragonleap/ and https://github.com/seahyc/dragon-leap. Don't post anywhere else for him; sharing it is his call.

## Undo

`gh repo edit seahyc/dragon-leap --visibility private --accept-visibility-change-consequences`, and revert the homepage commit. Forks and caches made while it was public stay public.
