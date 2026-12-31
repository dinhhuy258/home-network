# Vietnamese voice (Wyoming VieNeu and TinyASR)

VieNeu is a Python package behind the repo's own Wyoming server; TinyASR is a Rust binary built from source in the guest. The two are upgraded independently.

## Environment facts

| Item | Value |
|---|---|
| Guest | Proxmox LXC `voice` on pve1 (Debian 13, system Python 3.13; no `curl`, `git` or Rust) |
| Text-to-speech | Unit `wyoming-vieneu`, venv `/opt/vieneu/.venv`, package `vieneu` (upstream pnnbao97/VieNeu-TTS), port 10210 |
| Text-to-speech server | `/opt/vieneu/wyoming_vieneu.py`, a copy of `scripts/wyoming_vieneu.py`; keep both identical |
| Text-to-speech model | v3 Nano, `--voice Adam --steps 8 --sentence-silence 0.6`; the voice picked in Home Assistant overrides `--voice` |
| Text-to-speech model files | `/opt/vieneu/data` (`HF_HOME`); the unit sets `HF_HUB_OFFLINE=1`, so the service never downloads a model |
| Speech-to-text | Unit `wyoming-tinyasr`, `/opt/wyoming-tinyasr`, port 10301, `DynamicUser=yes` |
| Speech-to-text upstream | Server jarekmor/TinyASR_HomeAssistant, engine and `vi` model dkaraush/tinyasr |
| Speech-to-text versions | `/opt/wyoming-tinyasr/COMMITS`; without that file: server `2cc7e8d226c2db316ff58b6b8fdf6365e7201905`, engine `39021c5372df3d311c9968583c60331e03ab097b` |
| Favoured names | `/opt/wyoming-tinyasr/phrases.txt`, one per line; kept across upgrades |
| Database | None; no secrets in the guest |

Keep the Nano model: v3 Turbo falls behind playback on the N100 as soon as one CPU core is busy.
pve1 is off from 00:00 to 06:30; do not start an upgrade shortly before midnight.

## Check

```bash
pct exec <ID> -- bash -c '/opt/vieneu/.venv/bin/pip list 2>/dev/null | grep -E "^(vieneu|wyoming|sentence-stream) "; cat /opt/wyoming-tinyasr/COMMITS; md5sum /opt/vieneu/wyoming_vieneu.py'
```

Locally:

```bash
md5 -q .claude/skills/upgrade-service/scripts/wyoming_vieneu.py
curl -s https://pypi.org/pypi/vieneu/json | python3 -c 'import json,sys; d=json.load(sys.stdin)["info"]; print(d["version"], d["requires_python"])'
gh api repos/jarekmor/TinyASR_HomeAssistant/commits --jq '.[0:15][] | .sha + " " + (.commit.message | split("\n")[0])'
gh api repos/jarekmor/TinyASR_HomeAssistant/contents/Dockerfile -H "Accept: application/vnd.github.raw" | grep -E '^(FROM|ARG)'
gh api repos/jarekmor/TinyASR_HomeAssistant/compare/<installed>...<new> --jq '.files[] | .filename + "\n" + (.patch // "")'
```

- VieNeu: look for changes to what the server uses: `Vieneu(mode="v3nano", steps=)`, `infer(text, voice=, sway=)`, `list_preset_voices()`, `get_preset_voice()` and the 24 kHz output.
- TinyASR: read the whole diff of the server repo, because it is a small third-party project; compare its options with `ExecStart` from `systemctl cat wyoming-tinyasr`.
- The engine commit is the `TINYASR_REV` in the server's Dockerfile; do not build a newer one that the server has not adopted.

## Rollback point

VieNeu: record the installed version and the model revisions.

```bash
pct exec <ID> -- bash -c 'cd /opt/vieneu/data/hub && head -c 60 models--*/refs/main'
```

To roll back, reinstall `vieneu==<old>` into the venv, write the old revision back into each changed `refs/main` (no newline), and restart the unit.

TinyASR: the build keeps the replaced files as `.prev`. To roll back:

```bash
pct exec <ID> -- bash -c 'cd /opt/wyoming-tinyasr && for f in *.prev; do mv "$f" "${f%.prev}"; done; systemctl restart wyoming-tinyasr'
```

## Upgrade

Copy a script into the guest through the pane; the Mac prints the command to send:

```bash
f=<script>; echo "pct exec <ID> -- bash -c 'echo $(gzip -9c $f | base64 | tr -d '\n') | base64 -d | gunzip > <target>'"
```

VieNeu; the Python command after the `pip install` downloads new model files, if there are any:

```bash
pct exec <ID> -- systemctl reset-failed vieneu-upgrade 2>/dev/null
pct exec <ID> -- systemd-run --unit=vieneu-upgrade -E HOME=/root -E HF_HOME=/opt/vieneu/data -E PYTHONUTF8=1 -p StandardOutput=truncate:/root/vieneu-upgrade.log -p StandardError=append:/root/vieneu-upgrade.log /bin/bash -c 'set -e; systemctl stop wyoming-vieneu; /opt/vieneu/.venv/bin/pip install --no-cache-dir -U vieneu; /opt/vieneu/.venv/bin/python -c "from vieneu import Vieneu; Vieneu(mode=\"v3nano\")"; systemctl start wyoming-vieneu; echo UPGRADE-DONE'
```

If the unit fails, the service stays stopped: read the log, then roll back.
If the server needs a change for the new version, edit `scripts/wyoming_vieneu.py` and copy it to `/opt/vieneu/wyoming_vieneu.py` before the upgrade.

TinyASR; copy `scripts/tinyasr_build.py` to `/root/tinyasr_build.py` first. The service keeps running during the build:

```bash
pct exec <ID> -- systemctl reset-failed tinyasr-build 2>/dev/null
pct exec <ID> -- systemd-run --unit=tinyasr-build -E HOME=/root -p Nice=15 -p StandardOutput=truncate:/root/tinyasr-build.log -p StandardError=append:/root/tinyasr-build.log /bin/bash -c 'set -e; python3 /root/tinyasr_build.py <server commit>; systemctl restart wyoming-tinyasr; echo UPGRADE-DONE'
```

Poll every 10 s. The TinyASR build takes about three minutes and needs no extra RAM or cores.

Verify; the check runs from standard input and writes no files. The Mac prints the command to send:

```bash
echo "pct exec <ID> -- bash -c 'echo $(gzip -9c .claude/skills/upgrade-service/scripts/voice_vi_check.py | base64 | tr -d '\n') | base64 -d | gunzip | PYTHONUTF8=1 /opt/vieneu/.venv/bin/python -; systemctl is-active wyoming-vieneu wyoming-tinyasr; journalctl -u wyoming-vieneu -u wyoming-tinyasr -n 10 --no-pager -o cat | cut -c1-200'"
```

Expect `CHECK-DONE`, both units `active`, the voice `Trúc Ly` found, and each `heard` line equal to the `said` line apart from punctuation, capitals and digits.
One known miss does not fail the check: "Tắt quạt" can come back as "Bắt quạt", "Tách quạt" or similar.

## Clean up

```bash
pct exec <ID> -- bash -c 'rm -rf /opt/tinyasr-build /root/tinyasr_build.py /root/tinyasr-build.log /root/vieneu-upgrade.log; df -h / | tail -1'
pct fstrim <ID>
```

Remove `/opt/wyoming-tinyasr/*.prev` once the user is happy with the new version.
