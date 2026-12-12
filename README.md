# QuMol

> If you enjoy playing with building blocks, try playing with the building blocks of the universe in the quantum world.

QuMol is a 3D molecule-building game that runs in the browser on phones and desktops. Players build molecules atom by atom and submit them. Each submission is optimized and checked for stability, then scored. The biggest rewards go to small, stable molecules that are new to QuMol and not found in PubChem. Every submission adds to a growing molecular dataset.

## In the game

- **3D builder** with H, C, N, O, S and F, plus Add, Bond, Move and Delete modes, Undo, H+ (saturate with hydrogens) and Clear. Every button has a hover tooltip.
- **Quick placement:** clicking an element button drops an atom. The first goes at the center, the second 1 Å away, and later ones 1 Å from the newest atom that still has a free bond, in a VSEPR-like direction, never closer than 0.95 Å to anything. If every atom is saturated, the new atom goes into open space beside the molecule. Bonds are perceived from distance (within 1.2× the covalent radii, respecting valence, and never closing a 3- or 4-membered ring with a bond just made).
- **Formal charges and radicals:**
  - Charges are automatic. An O with 3 bonds or an N with 4 becomes **+**, and the nearest atom that is one bond short becomes **−**, so molecules stay neutral: carbon monoxide is `[C-]#[O+]`, nitromethane is `C[N+](=O)[O-]`. S can make 2, 4 or 6 bonds without a charge.
  - If free bonds remain at Build, the player chooses: fill them with H, or build a **radical**. Radicals can have at most 2 unpaired electrons, and the spin multiplicity is stored in the HashMol3D ID (`m2`, `m3`) and passed to UMA.
  - Ions (net charge) are not allowed yet.
- **Size:** up to 10 heavy atoms.
- **Tap a bond** to cycle single → double → triple → single, within each atom's valence. In Delete mode, tapping a bond breaks it. On desktop, bonds highlight on hover.
- **🌱 Beginner lesson** (`web/lesson.js`), for players who know nothing about atoms yet. It opens from the first-run intro, the ? guide and the Learn card. Ten short interactive steps on a 2D stage: what atoms and molecules are, the nucleus and electron shells (tap to label), valence electrons, the full shell with empty "seats", then dragging atoms together to share electrons: H–H, CH₄ (why carbon makes 4 bonds), H₂O (2 bonds and 2 lone pairs; dropping an H on a pair is refused with an explanation), NH₃, and O=O (tap the bond to share a second pair). It ends with a cheat sheet (bonds = 8 − outer electrons) and a quick check question. Electrons keep their atom's color, so each bond visibly holds one electron from each atom, and a ring around each atom fills as its shell fills. Every step has a *Show me* button that does it for you; progress is remembered.
- **🎓 Learn**:
  - **Elements**: animated Lewis dots, bonds vs. lone pairs, valence electrons, shapes, bond lengths and a fun fact for each element.
  - **Bonds & shapes**: tetrahedral, pyramidal, bent, trigonal planar, linear, single/double/triple bonds and rings. Each has a *Show me* button that loads an example into the 3D view.
  - **Quiz**: 12 questions with explanations and a streak counter.
- **XYZ panel**: the live formula, SMILES and XYZ coordinates as you build. Editing the coordinates changes the molecule. Adding or removing lines adds or removes atoms, and bonds are then guessed from distances (within 1.25× the covalent radii). It can be turned off and remembers your choice.
- **Live optimization:** when you Build, the atoms move as the server optimizes, frame by frame (streamed, up to 10 frames a second).
- **📈 Optimization plots**: a panel with the energy and the max force at every optimization step of your last build, filling in live while it runs. A dashed line marks each new stage (e.g. the saddle check). With UMA, the toy force field pre-relaxation is summarized in words, since it uses other units.
- **Reused calculations:** if anyone already built the same starting geometry (within 0.1 Å) with the same bonds and energy method, its stored result and trajectory are replayed instead of optimizing again. The result is scored as usual.
- **Fair scoring by input method**: a molecule loaded from Learn is `example` (no geometry or hand-built points). Coordinates edited in the XYZ panel make it `xyz` (geometry points, but no hand-built bonus). A molecule taken from the cooking pot is `cook` (no geometry or hand-built points). Clear resets it to `hand`.
- **🧙 Cauldron (cooking mode)**: see [Cooking mode](#cooking-mode).

## Quick start (game + server)

```bash
pip install -r requirements.txt
bash scripts/fetch_vendor.sh          # pinned, checksum-verified three.js + RDKit.js → web/vendor/
uvicorn qumol.app:app --host 127.0.0.1 --port 8000
# open http://localhost:8000
```

For a real deployment, use the deploy script below. It runs the server as a sandboxed service behind Tailscale.

The database is a single SQLite file, `qumol.db`, in the working directory. Set `QUMOL_DB` to put it somewhere else, and back it up by copying the file.

Without the backend (for example `cd web && python3 -m http.server`), the game runs in **offline mode**: scoring is done in the browser and saved only on that device.

## Deploy on a server (systemd + Tailscale)

On an Ubuntu or Debian machine with Tailscale installed, run:

```bash
curl -fsSL https://raw.githubusercontent.com/Autonomous-Scientific-Agents/QuMol/main/deploy/install.sh | bash                    # tailnet only
curl -fsSL https://raw.githubusercontent.com/Autonomous-Scientific-Agents/QuMol/main/deploy/install.sh | TAILSCALE=funnel bash   # public link
```

The script:

1. Clones or updates the code into `~/qumol`, creates a virtualenv, and downloads the pinned front-end libraries, checking their checksums.
2. Installs a sandboxed `qumol` systemd service listening only on `127.0.0.1:8010`.
3. Stores the database in `~/qumol/data/qumol.db`, readable only by the service.
4. Publishes the game over Tailscale HTTPS on port 8443, so nothing you already serve on 443 is touched.

Re-run it to update. Options: `APP_DIR`, `PORT`, `METHOD=uma`, `TAILSCALE=serve|funnel|off`, `TS_PORT`, and `REF` to pin a tag or commit.

## Security

The game is meant to be safe to expose publicly through Tailscale Funnel.

- **Accounts:** random 256-bit login tokens and 80-bit recovery codes. Only SHA-256 hashes are stored, and codes are compared in constant time. Recovering an account rotates its token.
- **Abuse limits:** these are per player and per IP, and can be changed with the `QUMOL_*` environment variables at the top of `qumol/app.py`.
  - Sign-ups: 20 per IP per hour.
  - Recovery attempts: 10 per IP per hour, and 5 per IP per nickname.
  - Submissions: 20 per minute and 1,000 per day per player; 40 per minute and 3,000 per day per IP.
  - Reads: 120 per minute per IP.

  Exceeding a limit returns `429` with `Retry-After`.
- **Compute protection:**
  - At most 2 optimizations run at once (`QUMOL_WORKERS`), and extra requests get a quick `503`; the game retries automatically.
  - Each player can have only one submission in flight.
  - Bonds longer than 4 Å are rejected.
  - Health checks stay responsive under load. In a stress test with 55 concurrent worst-case submissions, health checks answered in under 0.05 s.
- **Storage:**
  - Request bodies are capped at 256 KB.
  - Molecules are capped at 10 heavy atoms (60 atoms in total).
  - New data is refused when the disk has less than 1 GB free (`QUMOL_MIN_FREE_MB`).
  - Leaderboards and stats are cached for 30 s.
- **Web:**
  - A strict Content-Security-Policy with no inline or third-party scripts. SMILES are computed on the server, so the page needs no `eval`; `'wasm-unsafe-eval'` is allowed only so the RDKit WebAssembly fallback can run if the server stops answering.
  - `nosniff`, `frame-ancestors 'none'`, `no-referrer` and HSTS headers.
  - All user-controlled text is rendered with `textContent`.
  - All SQL is parameterised.
  - Validation errors never echo input back.
  - API docs are off unless `QUMOL_DOCS=1`.
- **Supply chain:** three.js and RDKit.js are pinned and checked against SHA-256 checksums of their npm tarballs, then served from our own origin.
- **Service sandbox:**
  - Runs as a systemd service with `ProtectSystem=strict`.
  - `ProtectHome=tmpfs` hides the rest of your home directory; only the app folder is mounted, read-only, and only `data/` is writable.
  - `NoNewPrivileges`, a system-call filter, no capabilities, and a memory cap.
- **Network:** the server binds to `127.0.0.1`, so it is reachable only through Tailscale. `X-Forwarded-For` is trusted only from localhost.

After deploying, check that `journalctl -u qumol` shows players' real IP addresses. The per-IP limits depend on Tailscale passing them through.

### On a Mac (LaunchAgent)

`deploy/install-macos.sh` does the same on macOS without sudo. It needs the Xcode Command Line Tools (`xcode-select --install`) and [uv](https://docs.astral.sh/uv/).

```bash
METHOD=uma PROXY=cloudflare bash deploy/install-macos.sh                         # server only
METHOD=uma CF_TOKEN_FILE=~/.cloudflared/qumol-tunnel.token bash deploy/install-macos.sh   # plus the Cloudflare Tunnel
```

It runs the server, and optionally `cloudflared` (downloaded and checksum-verified), as LaunchAgents. Logs go to `~/qumol/data/logs/`.

For a dedicated server, use **daemon mode** instead (it asks for sudo):

```bash
MODE=daemon METHOD=uma CF_TOKEN_FILE=~/.cloudflared/qumol-tunnel.token bash deploy/install-macos.sh
MODE=daemon METHOD=uma MIGRATE_FROM=~/qumol/data CF_TOKEN_FILE=... bash deploy/install-macos.sh   # move an agent-mode install over
```

- The server runs as a hidden `_qumol` user and the tunnel as `_cloudflared`. Neither can read your home folder, and the server can't read the tunnel token.
- The code is in `/usr/local/qumol`, readable by the service but not writable. The data is in `/usr/local/qumol/data`, which only `_qumol` can open. Logs go to `/Library/Logs/qumol/`, readable by admins.
- It starts at boot without anyone logged in. With FileVault on, someone still has to unlock the disk after a reboot.

In both modes the models are downloaded at install time and the server runs with `HF_HUB_OFFLINE=1`, so it never holds the Hugging Face token. Re-run the same command to update.

`deploy/macos-harden.sh` locks down the Mac itself:

- ssh: keys only.
- The application firewall, with stealth mode.
- AirPlay Receiver off.
- Your home folder readable only by you.

It leaves Bluetooth, Handoff and Universal Clipboard alone.

Differences from Linux:

- A LaunchAgent runs only while you're logged in. Disable sleep (`sudo pmset -a sleep 0`) on any server.
- macOS has no systemd sandbox. Agent mode runs as your user, and daemon mode uses separate users instead.
- UMA runs on the CPU, because fairchem accepts only `cpu` or `cuda`, not Apple's `mps`.
- Never run the same tunnel token on two servers at once: Cloudflare would split players between two databases.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `QUMOL_DB` | `qumol.db` | SQLite database path |
| `QUMOL_METHOD` | `toyff` | Energy method: `toyff`, `uma`, or `emt` (EMT is for testing only) |
| `QUMOL_UMA_MODEL` | `uma-s-1p2p1` | UMA checkpoint, the newest and fastest small model (needs `fairchem-core` and accepted access to the gated weights) |
| `QUMOL_DEVICE` | `cpu` | Device for ML potentials |
| `QUMOL_CLIENT_IP_HEADER` | (none) | Header holding the player's address behind a proxy, e.g. `cf-connecting-ip` for Cloudflare Tunnel (set by `PROXY=cloudflare` in the installer) |
| `QUMOL_PRERELAX` | `toyff` | Relax with the toy force field before the ML potential (faster, fewer blow-ups); `none` turns it off |
| `QUMOL_OPTIMIZER` | `BFGS` | ASE optimizer for ML potentials: `BFGS`, `LBFGS` or `FIRE`. Anything but BFGS is recorded as its own method version (e.g. `uma-s-1p2p1+FIRE`) |
| `QUMOL_UMA_SETTINGS` | `auto` | UMA inference settings. `auto` is `merged` on a CPU and fairchem's `default` (UMA Nitro) on a GPU. `merged` keeps a copy of the model with its experts merged for each molecule's composition (elements, charge and spin), the 8 most recent kept: the same energies, 1.2–2.3× faster per call, and different molecules optimize in parallel. On a CPU, fairchem's `default` merges and compiles for the first molecule only, then falls back to the plain model for good; it needs `g++` and the Python headers, without which QuMol uses `batch` and logs a warning. `batch` never merges or compiles |
| `QUMOL_TORCH_THREADS` | `1` on a CPU | Threads per model call. QuMol's molecules are too small to split well: on an Apple M5, 1 thread was fastest for UMA and as fast as 4 for ANI-1xnr, and it leaves cores for parallel optimizations |
| `QUMOL_WORKERS` | `2` | Optimizations allowed at once. With an ML potential they take turns on the one loaded model |
| `QUMOL_PUBCHEM` | `1` | Set to `0` to skip live PubChem lookups (a local-table miss then counts as not in PubChem) |
| `QUMOL_PUBCHEM_DB` | `pubchem.sqlite` next to the database | Local PubChem lookup table |
| `QUMOL_PUZZLE_FILES` | | Extra puzzle files, `:`-separated (besides any `*.json` in `puzzles/` next to the database) |
| `QUMOL_COOK_METHOD` | `ani1xnr` | Potential for cooking mode: `ani1xnr` (needs `torchani`), `uma` or `emt` (tests only). Without it installed, the cauldron button stays hidden |
| `QUMOL_COOKS_PER_MIN`, `QUMOL_COOKS_PER_DAY`, `QUMOL_COOKS_PER_IP_MIN` | 6, 300, 12 | Cooking limits per player and per IP |
| `QUMOL_DOCS` | | Set to `1` to serve the API docs at `/docs` |
| `QUMOL_MAX_BODY` | `262144` | Request body cap in bytes |
| `QUMOL_MIN_FREE_MB` | `1024` | Refuse new data below this much free disk |
| `QUMOL_CACHE_SECONDS` | `30` | How long leaderboards and stats are cached |
| `QUMOL_SIGNUPS_PER_IP_HOUR`, `QUMOL_RECOVERS_PER_IP_HOUR`, `QUMOL_RECOVERS_PER_NICK_HOUR`, `QUMOL_SUBMITS_PER_MIN`, `QUMOL_SUBMITS_PER_DAY`, `QUMOL_SUBMITS_PER_IP_MIN`, `QUMOL_SUBMITS_PER_IP_DAY`, `QUMOL_READS_PER_IP_MIN` | see Security | Abuse limits |

## How it fits together

```
web/index.html          the game page: layout and styles
web/app.js              the game: three.js builder, effects, sign-up, leaderboards, puzzles
qumol/app.py            FastAPI: players, submissions, leaderboards, stats, serves the game
qumol/scoring.py        submission pipeline: optimize → hash → store → score
qumol/chem.py           validation, HashMol3D identifiers, SMILES (RDKit), sanity checks
qumol/calculators/      pluggable energy methods (toy force field; any ASE calculator, e.g. UMA)
qumol/cook.py           cooking mode: reactive MD in a beaker, products saturated with H
qumol/puzzles.py        puzzle mode: reference structures, daily set, RMSD scoring
qumol/pubchem.py        PubChem lookups (local table, then the web API)
qumol/security.py       body limit, security headers, rate limits, compute slots
qumol/db.py             SQLite schema
scripts/export_dataset.py   dump collected molecules as extended XYZ
scripts/cook_md.py          one cook from the command line (UMA, ANI, xTB, EMT); cook_sweep.py runs a grid
```

### Accounts

Players choose a nickname and get a secret login token, kept in their browser, plus a **recovery code** shown once. The recovery code restores the account on a new device. Only hashes of the token and code are stored. Players can also give an **optional email** at signup (or later, from their collection) so we can contact them, for example about a discovery. It is never shown publicly or returned to anyone but its owner. A `google_sub` column is reserved for adding Google sign-in later.

*Log out* (in the collection) only forgets the token in that browser, after warning that the recovery code is needed to sign back in.

### Data model

- **geometries** holds unique 3D structures keyed by their **HashMol3D** identifier (library defaults: frame method, 1e-4 Å grid). Each row also keeps the quantized canonical descriptor and the standardized principal-axes geometry, so the same structure submitted twice, translated or rotated, is stored once.
- **methods** has one row per energy method and version. Adding a new potential means adding a row; old results stay.
- **calculations** holds results of a method on a geometry: a single point on the input, and an optimization pointing to the optimized geometry. They are unique per geometry, method and kind, so rescoring with a better potential just adds rows.
- **submissions** has one row per player submission. It stores the raw XYZ and bonds exactly as sent, the input and optimized geometry ids, the SMILES and InChIKey, energies, stability, PubChem status, score and score breakdown.
- **opt_cache** stores finished optimizations for reuse, keyed by a HashMol3D hash of the raw submitted geometry on a 0.1 Å grid, the submitter's SMILES (bonding, charges and radicals) and the method. Where an optimization ends up depends on where it starts, so the key is the start, not the molecule. Each row keeps the start, the result and up to 400 trajectory frames with their energies and forces (zlib-compressed JSON), plus a hit counter. On a hit, the stored atoms are matched to the new submission's (graph mapping plus best rotation, as in puzzles) and the trajectory is moved into the new player's atom order and frame. Atoms must map with their bond orders and formal charges (O=O–O and O–O=O hash alike and share a SMILES), and a stored start more than 0.2 Å RMSD away is not reused. The first result for a start is kept.
- **pubchem_cache** remembers PubChem lookups.

The server is authoritative: it recomputes every energy itself, so scores can't be faked from the browser.

### API

| Method | Path | |
|---|---|---|
| POST | `/api/players` | `{nickname, email?}` → token and recovery code |
| POST | `/api/players/recover` | `{nickname, recovery_code}` → new token |
| PATCH | `/api/me` | `{email}` sets or clears the contact email |
| GET | `/api/puzzles/daily` | today's five puzzles (name, formula, SMILES; your status if signed in) |
| POST | `/api/puzzles/start` | `{puzzle_id?, daily}` → attempt id; starts the clock (no id: random) |
| POST | `/api/puzzles/solve` | `{attempt_id, atoms, bonds}` → not the target (with a tip), or the score, RMSD, outline and biggest differences |
| GET | `/api/me` | totals for the signed-in player |
| GET | `/api/badges` | the player's badge ladders (count, tiers earned) and one-off badges, with titles and icons from `badges.toml` |
| POST | `/api/badges/event` | `{event}` (`lesson` or `quiz`) records something only the browser sees; returns the badges |
| POST | `/api/cook/stream` | `{atoms:[{el,x,y,z}], temp, duration_fs}` (the player's placement; C, N, O, H; 15–1000 fs) or `{recipe:{C,N,O,H}, temp, duration_fs}` (scattered at random) → streamed newline-delimited JSON: `start` (symbols, beaker radius, start positions), `frame` events (coords, time, set and kinetic temperature, the pot's fragments), then `result` with the products saturated with H (each with `copies`: the pot atoms it came from and the added H in pot coordinates). Nothing is scored or stored |
| POST | `/api/submissions` | `{atoms:[{el,x,y,z}], bonds:[[i,j,order]], input_method (hand\|xyz\|example\|smiles\|2d\|cook), mode}` |
| POST | `/api/submissions/stream` | the same body, streamed as newline-delimited JSON: `start` (method, atom count, `reused`), then `frame` events (`coords` plus the `points` [stage, step, energy, max force] since the last frame), keep-alive `ping`s, and finally `result` (the usual response) or `error` (`status`, `detail`). The calculation finishes and is stored even if the client disconnects |
| GET | `/api/submissions/mine` | the player's history |
| GET | `/api/leaderboards` | the available categories |
| GET | `/api/leaderboard/{category}` | overall, hand, xyz, cook, weekly, small, discoveries, molecules, records, puzzles |
| GET | `/api/geometries/{id}.xyz` | standardized geometry |
| GET | `/api/stats`, `/api/health` | health includes the QuMol `version` and the deployed git `commit` (shown in the ☰ menu and the ? card) |

Authenticated calls send `Authorization: Bearer <token>`. Interactive docs are at `/docs` when the server runs with `QUMOL_DOCS=1`.

## Scoring

The score card shows the compound's name, formula, SMILES and PubChem link at the top, then the score lines in this order. Each line has a label, points, and a short detail. The score is the sum of the lines.

| Label | Points | Detail |
|---|---|---|
| New QuMol formula | +1,000 | first time anyone builds this molecular formula |
| Formula record | +300 | lowest energy yet for a formula |
| New QuMol SMILES | +100 | first time anyone builds this molecule |
| SMILES record | +100 | lowest energy yet for an existing molecule |
| Stable | +50 | |
| Hand-built | +50 | built in the 3D editor |
| Geometry | up to 100 | ΔE per atom between your geometry and the optimum (hand-built and XYZ only) |
| Saddle point | 0 | the structure rolled off a saddle point to a minimum |
| Radical | 0 | number of unpaired electrons |
| Formal charges | +50 | e.g. ⁻C≡O⁺, nitro groups |
| Not in PubChem | 1,000 × 10^(3 / atoms) | a rare find (not proof it is new to science); all atoms count, hydrogens included: 31,623 for 2 atoms, 10,000 for 3, 2,154 for 9, approaching 1,000 for large molecules; stable molecules only (later also verified transition states) |
| Bond types | +20 per bond type | each distinct element pair and bond order counts once (C–H, C–C, C=C, C–O, …); ethanol has 4 types, so +80; stable molecules only (later also verified transition states) |

All points need a **stable** molecule with a readable SMILES. Otherwise the card shows *Optimization failed*, *Not converged* or *Unstable* in place of *Stable*, and every line scores 0. Resubmitting a molecule you already have is stored but scores 0 (*Already collected*). Point values live in `POINTS` in `qumol/scoring.py`.

A player's ⭐ total is the sum of their build scores and their counted puzzle scores (see Puzzle mode). It is computed from both tables on every read (`db.player_total`), so puzzle points earned before this rule also count. The point leaderboards (overall, weekly) include puzzle points too.

The game shows up to 50 players each on Overall, This week, Discoveries, Chefs and Puzzles.

## Badges

Badges are fun titles for playing; they don't add points. They are defined in **`qumol/badges.toml`**: edit a title, icon, hint or threshold there and the server picks it up on the next request (no restart). The file's header explains the rules.

- **Ladders** give a new title each time a count reaches a tier: molecules built (🍼 Baby Bonder → 👑 Avogadro's Favorite), puzzles solved (🔍 Curious Electron → 🏛️ Professor Puzzle), molecules cooked (🥄 Kitchen Apprentice → ⭐ Three-Michelin-Electron Chef) and the ⭐ total (✨ Spark → 🌌 Big Bang).
- **One-off badges** for things like finishing the beginner lesson, a perfect quiz, building water, CO₂ or ethanol, a first double or triple bond, a ring, or cooking something you never built by hand.

Nothing is stored per badge: `qumol/badges.py` works them out from a player's submissions, counted puzzle solves and `player_events` (lesson and quiz, reported by the browser), so existing players get every badge they have already earned. The browser remembers which badges it has celebrated and pops up the new ones after a build, a puzzle, cooking, the lesson or the quiz. The first time, it shows one summary instead. *My badges* in the collection lists them all, with locked ones greyed out and a progress bar to the next title.

## Puzzle mode

The 🧩 button opens puzzles: the player gets a molecule's name, formula and SMILES and builds it by hand, against a clock that the server keeps. A **Check** compares the build with the molecule's experimental 3D structure:

- The molecule must be the target (same SMILES as QuMol computes for the reference). A wrong build gets a tip and the clock keeps running.
- **Geometry match:** 1000 × exp(−RMSD / 0.25 Å). The RMSD is over all atoms, after the best symmetry-equivalent atom mapping and the best rotation (mirror images allowed).
- **Speed:** up to 500, decaying with time, more slowly for bigger molecules.
- **Difficulty bonus:** harder puzzles pay more. Each puzzle has a level from 1 to 5 (★), the same bins as the daily slots: 1–2, 3, 4, 5 and 6+ heavy atoms. Geometry + speed is multiplied by 1×, 1.5×, 2×, 2.5× or 3×, and the extra shows as its own line.
- The lines add up to the puzzle score, which goes into the player's ⭐ total. Only counted solves score; a practice solve scores 0.
- After solving, the experimental structure appears as a green outline over the player's, with the bond lengths that differ most.
- During a puzzle, examples and XYZ editing are off (📏 Measure stays on, to help match the lengths and angles); the player's own work comes back on exit.

Every day (UTC) brings five puzzles from easy to hard, the same for everyone, plus random puzzles from the whole set. Only a player's first solve of each puzzle counts: once in free play, and once each time it is a daily puzzle. The Puzzles leaderboard sums points from counted solves in free play and daily puzzles. It ranks by all-time points, then points from the last seven days, then points earned today (UTC).

Reference structures: the 80 SE100 molecules in `puzzles/se100_geometries.json` (see `puzzles/README.md`). Extra sets in the same format, for example a private CCCBDB set kept out of the repo (`scripts/build_cccbdb_puzzles.py`), are loaded from any `*.json` in a `puzzles/` folder next to the database (`data/puzzles/` in a deployment), or from `QUMOL_PUZZLE_FILES=/path/a.json:/path/b.json`. Restart the server after adding one.

### PubChem names and links

QuMol looks molecules up by InChIKey in a local table built from the PubChem dump (`CID-InChI-Key.gz`, `CID-Title.gz`). Only compounds the game can build are kept: at most 10 heavy atoms, only H, C, N, O, S and F, and a single neutral component. Build the table once and copy it next to the database:

```bash
python3 scripts/build_pubchem_index.py --src /path/to/pubchem --out pubchem.sqlite
scp pubchem.sqlite chemgraphserver:~/qumol/data/pubchem.sqlite
```

Without the table, QuMol falls back to PubChem's web API. That fallback gives a yes/no answer and a CID, but no names. A compound missing from the table is double-checked online before the +1,000 bonus is awarded, because the dump may be older than PubChem. If that check fails, PubChem status counts as unknown and no bonus is given.

## Known limitations

- The default `toyff` method is a **toy force field**: harmonic bonds and angles plus soft repulsion, with no torsions. Every bonding pattern relaxes to an energy near zero, so formula records aren't chemically meaningful until a real potential (`QUMOL_METHOD=uma`) is switched on. The UMA adapter is written but untested.
- There are no vibrational frequencies yet, so stability is judged by convergence, a check that bonds are intact, and a saddle-point "nudge" test.

## Tests

```bash
pip install pytest httpx ase
pytest -q
```

## Roadmap

- Run UMA as the scoring method, and rescore old submissions with it.
- Frequency analysis, and a transition-state mode.
- 2D drawing, SMILES and XYZ input in the UI. The API already accepts them.
- GDB-13 novelty bonus.
- Optional Google sign-in.

## Cooking mode

The cauldron button (shown when the server has a cooking potential) opens the kitchen, set in a fantasy alchemy lab (an inline SVG backdrop behind a transparent WebGL canvas). Tapping C, N, O or H drops an atom into the cauldron at a random spot (up to 10 heavy atoms and 10 H); atoms can be dragged around inside the pot, and tapping one scoops it out. The camera stays fixed on the cauldron while it is filled and cooked; once the cook ends the player can drag to turn the pot (and zoom) to look at the products. The temperature slider (300–3000 K), the time slider sets the cook length (15 fs to 1 ps), and Cook starts the run; bubbles rise and a timer fills while it cooks. When it ends the view stays on the pot: the tray offers to sprinkle hydrogens on the free bonds (a salt-shaker flourish, each H falling onto its bond), then lists the molecules with checkboxes and adds the chosen ones to the player's collection (scored like any submission, input method `cook`), or opens one in the builder with its Build button. Every step has synthesized sound.

1. The server starts from the player's positions (or scatters a recipe at least 2 Å apart) in a spherical beaker (about 12 Å³ per atom, held by a soft harmonic wall).
2. Langevin molecular dynamics with a reactive potential over the chosen length. The first 20% heats from 300 K to the chosen temperature, 60% holds it, 20% cools; 1 fs steps (0.5 fs when H is in the pot), then a quench. The atoms move live in the game, and the readout shows the time, the set and actual temperatures, and the fragments in the pot.
3. Each fragment with two or more heavy atoms becomes a product: bond orders are read from bond lengths (shortest first, within valence) and every free valence gets a hydrogen, like H+.
4. The player picks a product. It loads into the builder as input method `cook`, and Build optimizes and scores it with the server's usual method. Cooked molecules don't earn hand-built or geometry points and have their own Chefs leaderboard.

The default potential is ANI-1xnr (torchani, MIT), a reactive C/H/N/O model; a cook takes a few seconds on a laptop CPU. In tests on bare atoms its products were close to UMA's, which is about 10× slower. ANI-2x does not work here, because its atoms never bond. Bonds form within 10–50 fs, so the products depend mostly on where the atoms start. The temperature changes the products little so far.
