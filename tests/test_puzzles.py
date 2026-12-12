import numpy as np

from conftest import player


def test_email_is_optional_private_and_editable(client):
    r = client.post("/api/players", json={"nickname": "ada", "email": " ada@example.org "})
    assert r.status_code == 200
    h = {"Authorization": "Bearer " + r.json()["token"]}
    assert client.get("/api/me", headers=h).json()["email"] == "ada@example.org"
    assert client.post("/api/players", json={"nickname": "bob", "email": "not-an-email"}).status_code == 400
    assert client.post("/api/players", json={"nickname": "cy", "email": ""}).status_code == 200  # empty = none
    assert client.patch("/api/me", json={"email": "ada@lab.gov"}, headers=h).json()["email"] == "ada@lab.gov"
    assert client.patch("/api/me", json={"email": ""}, headers=h).json()["email"] is None
    # never on public boards
    assert "email" not in str(client.get("/api/leaderboard/overall").json())


def _water(scale=1.0, shift=0.0):
    # SE water: r(OH) 0.9573 Å, HOH 104.53°
    t = np.radians(104.53 / 2)
    r = 0.9573 * scale
    atoms = [("O", 0, 0, 0), ("H", r * np.sin(t), r * np.cos(t), 0), ("H", -r * np.sin(t), r * np.cos(t), 0)]
    return [{"el": e, "x": x + shift, "y": y, "z": z} for e, x, y, z in atoms], [[0, 1, 1], [0, 2, 1]]


def test_daily_set_and_solving(client, monkeypatch):
    from qumol import puzzles

    h, _ = player(client)
    daily = client.get("/api/puzzles/daily", headers=h).json()
    assert len(daily["puzzles"]) == 5 and daily["total_puzzles"] == 80 and daily["unsolved"] == 80
    assert "unsolved" not in client.get("/api/puzzles/daily").json()  # anonymous
    heavy = [p["heavy"] for p in daily["puzzles"]]
    assert heavy == sorted(heavy)  # easy to hard
    assert all(p["smiles"] and "coords" not in p for p in daily["puzzles"])  # name, formula, SMILES; no 3D

    # solve water as a free-play puzzle
    start = client.post("/api/puzzles/start", json={"puzzle_id": "se100-water"}, headers=h).json()
    aid = start["attempt_id"]
    assert start["puzzle"]["formula"] == "H2O" and not start["practice"]

    # wrong molecule: hydrogen peroxide-ish fragment (OH radical) gets a tip, not a score
    wrong = client.post("/api/puzzles/solve", headers=h, json={
        "attempt_id": aid, "atoms": [{"el": "O", "x": 0, "y": 0, "z": 0}, {"el": "H", "x": 0.97, "y": 0, "z": 0}],
        "bonds": [[0, 1, 1]]}).json()
    assert wrong["correct"] is False and wrong["tip"]

    # the right skeleton without hydrogens gets the hydrogen tip
    no_h = client.post("/api/puzzles/solve", headers=h, json={
        "attempt_id": aid, "atoms": [{"el": "O", "x": 0, "y": 0, "z": 0}], "bonds": []})
    assert no_h.status_code == 200 and "forget hydrogens" in no_h.json()["tip"]
    # a wrong skeleton with many free bonds (> 2) gets a tip about the atoms instead of a 400
    cc = client.post("/api/puzzles/solve", headers=h, json={
        "attempt_id": aid, "atoms": [{"el": "C", "x": 0, "y": 0, "z": 0}, {"el": "C", "x": 1.5, "y": 0, "z": 0}],
        "bonds": [[0, 1, 1]]})
    assert cc.status_code == 200 and cc.json()["tip"] == "The target has 3 atoms; yours has 2."

    atoms, bonds = _water(scale=1.05, shift=4.0)
    ok = client.post("/api/puzzles/solve", headers=h, json={"attempt_id": aid, "atoms": atoms, "bonds": bonds}).json()
    assert ok["correct"] and 0.02 < ok["rmsd"] < 0.06 and ok["tries"] == 4
    assert ok["score"] == sum(l[1] for l in ok["lines"]) > 0
    # puzzle points count toward the ⭐ total and the overall and weekly boards
    assert ok["total"] == ok["score"] == client.get("/api/me", headers=h).json()["total"]
    for board in ("overall", "weekly"):
        assert client.get(f"/api/leaderboard/{board}").json()["rows"][0]["value"] == ok["score"]
    assert len(ok["ghost"]) == 3 and ok["diffs"][0]["experiment"] == 0.957
    assert client.post("/api/puzzles/solve", headers=h, json={"attempt_id": aid, "atoms": atoms, "bonds": bonds}).status_code == 409
    assert client.get("/api/puzzles/daily", headers=h).json()["unsolved"] == 79  # drives "all puzzles solved"

    # a second solve of the same puzzle is practice: no points
    again = client.post("/api/puzzles/start", json={"puzzle_id": "se100-water"}, headers=h).json()
    assert again["practice"]
    r2 = client.post("/api/puzzles/solve", headers=h, json={"attempt_id": again["attempt_id"], "atoms": atoms, "bonds": bonds}).json()
    assert r2["correct"] and r2["score"] == 0 and r2["practice"] and r2["total"] == ok["score"]

    # other players can't use your attempt
    other, _ = player(client, "eve")
    assert client.post("/api/puzzles/solve", headers=other, json={"attempt_id": aid, "atoms": atoms, "bonds": bonds}).status_code == 404

    # A daily solve earns points even if the player already solved that puzzle in free play.
    monkeypatch.setattr(puzzles, "daily", lambda day=None: [puzzles.load()["se100-water"]])
    daily_attempt = client.post("/api/puzzles/start", headers=h, json={
        "puzzle_id": "se100-water", "daily": True,
    }).json()
    assert not daily_attempt["practice"]
    daily_solve = client.post("/api/puzzles/solve", headers=h, json={
        "attempt_id": daily_attempt["attempt_id"], "atoms": atoms, "bonds": bonds,
    }).json()
    assert daily_solve["score"] > 0
    row = client.get("/api/leaderboard/puzzles").json()["rows"][0]
    assert row["all_time"] == row["weekly"] == row["daily"] == ok["score"] + daily_solve["score"]


def test_puzzle_leaderboard_ranks_by_all_time_then_weekly_then_daily(client):
    from datetime import datetime, timedelta, timezone

    from qumol import db

    for nickname in ("veteran", "today", "yesterday", "recent"):
        player(client, nickname)
    now = datetime.now(timezone.utc)
    yesterday = (now - timedelta(days=1)).timestamp()
    older = (now - timedelta(days=8)).timestamp()
    con = db.connect()
    with con:
        con.executemany(
            """INSERT INTO puzzle_attempts (player_id, puzzle_id, day, started_at, solved_at, counted, score)
               SELECT id, ?, ?, ?, ?, ?, ? FROM players WHERE nickname=?""",
            [
                ("se100-water", None, older, older, 1, 120, "veteran"),
                ("se100-water", (now - timedelta(days=1)).date().isoformat(), yesterday, yesterday, 1, 40, "today"),
                ("se100-water", None, now.timestamp(), now.timestamp(), 1, 20, "today"),
                ("se100-ammonia", None, older, older, 1, 40, "today"),
                ("se100-water", None, yesterday, yesterday, 1, 60, "yesterday"),
                ("se100-ammonia", None, older, older, 1, 40, "yesterday"),
                ("se100-water", None, now.timestamp(), now.timestamp(), 1, 50, "recent"),
                ("se100-ammonia", None, older, older, 1, 50, "recent"),
                ("se100-water", None, now.timestamp(), now.timestamp(), 0, 999, "recent"),
            ],
        )
    con.close()
    rows = client.get("/api/leaderboard/puzzles").json()["rows"]
    assert [(r["nickname"], r["all_time"], r["weekly"], r["daily"]) for r in rows] == [
        ("veteran", 120, 0, 0),
        ("today", 100, 60, 20),
        ("yesterday", 100, 60, 0),
        ("recent", 100, 50, 50),
    ]
    assert [r["rank"] for r in rows] == [1, 2, 3, 4]
    assert "puzzle_daily" not in client.get("/api/leaderboards").json()


def test_symmetry_aware_rmsd():
    from qumol import puzzles

    p = puzzles.load()["se100-benzene"]
    rng = np.random.default_rng(3)
    perm = rng.permutation(p["n_atoms"])
    inv = np.argsort(perm)
    rot = np.linalg.qr(rng.normal(size=(3, 3)))[0]  # may include a reflection
    x = p["coords"][perm] @ rot + 2.0
    bonds = [(int(inv[a]), int(inv[b]), o) for a, b, o in p["bonds"]]
    res = puzzles.compare(p, [p["symbols"][i] for i in perm], x, bonds)
    assert res["rmsd"] < 1e-6
    assert np.allclose(np.array(res["ghost"]), x, atol=1e-3)  # reference lands on the player's atoms


def test_private_puzzle_folder(client, tmp_path, monkeypatch):
    """Puzzle files dropped in data/puzzles/ (next to the database) are loaded too."""
    import json

    from qumol import db, puzzles

    folder = db.db_path().parent / "puzzles"
    folder.mkdir()
    (folder / "extra_geometries.json").write_text(json.dumps({"molecules": [{
        "name": "Methane", "formula": "CH4", "reference": {"text": "test"},
        "atoms": [["C", 0, 0, 0], ["H", 0.629, 0.629, 0.629], ["H", -0.629, -0.629, 0.629],
                  ["H", -0.629, 0.629, -0.629], ["H", 0.629, -0.629, -0.629]],
        "bonds": [[0, 1, 1], [0, 2, 1], [0, 3, 1], [0, 4, 1]]}]}))
    puzzles.reset_cache()
    try:
        assert "extra-methane" in puzzles.load()
    finally:
        puzzles.reset_cache()


def test_rmsd_with_many_hydrogen_orderings():
    """Several methyl rotors give too many hydrogen orderings to try; the best one is still found."""
    from qumol import puzzles

    C = np.array([[0, 0, 0], [1.53, 0, 0], [-0.51, 1.44, 0], [-0.51, -0.72, 1.25], [-0.51, -0.72, -1.25]])
    symbols, coords, bonds = ["C"] * 5, list(C), [(0, i, 1) for i in range(1, 5)]
    for i in range(1, 5):  # neopentane: 4 methyls, (3!)^4 = 1296 orderings
        d = C[i] / np.linalg.norm(C[i])
        a = np.cross(d, [0.3, 1, 0.2]); a /= np.linalg.norm(a)
        b = np.cross(d, a)
        for k in range(3):
            t = 2 * np.pi * k / 3
            bonds.append((i, len(symbols), 1)); symbols.append("H")
            coords.append(C[i] + 1.09 * (0.334 * d + 0.943 * (np.cos(t) * a + np.sin(t) * b)))
    p = {"symbols": symbols, "coords": np.array(coords), "bonds": bonds}
    perm = np.random.default_rng(5).permutation(len(symbols))
    inv = np.argsort(perm)
    res = puzzles.compare(p, [symbols[i] for i in perm], p["coords"][perm] + 1.0,
                          [(int(inv[a]), int(inv[b]), o) for a, b, o in bonds])
    assert res["rmsd"] < 1e-6


def _shuffled(p, seed):
    perm = np.random.default_rng(seed).permutation(len(p["symbols"]))
    inv = np.argsort(perm)
    return ([p["symbols"][i] for i in perm], np.asarray(p["coords"])[perm] + 1.0,
            [(int(inv[a]), int(inv[b]), o) for a, b, o in p["bonds"]])


def test_rmsd_without_heavy_atoms():
    from qumol import puzzles

    p = {"symbols": ["H", "H"], "coords": np.array([[0, 0, 0], [0.741, 0, 0]]), "bonds": [(0, 1, 1)]}
    symbols, x, bonds = _shuffled(p, 1)
    assert puzzles.compare(p, symbols, x, bonds)["rmsd"] < 1e-6


def test_bridging_hydrogens_map_one_to_one():
    """Diborane: each bridging H is bonded to both borons, but maps to a single player atom."""
    from qumol import puzzles

    coords = [[0.885, 0, 0], [-0.885, 0, 0], [0, 0.97, 0], [0, -0.97, 0],
              [1.45, 0, 1.04], [1.45, 0, -1.04], [-1.45, 0, 1.04], [-1.45, 0, -1.04]]
    bonds = [(0, 2, 1), (0, 3, 1), (1, 2, 1), (1, 3, 1), (0, 4, 1), (0, 5, 1), (1, 6, 1), (1, 7, 1)]
    p = {"symbols": ["B", "B"] + ["H"] * 6, "coords": np.array(coords, dtype=float), "bonds": bonds}
    symbols, x, pbonds = _shuffled(p, 2)
    res = puzzles.compare(p, symbols, x, pbonds)
    assert res["rmsd"] < 1e-6
    assert all(g is not None for g in res["ghost"])  # every player atom got exactly one reference atom
    for idx in puzzles._mappings(p, symbols, pbonds, x):
        assert sorted(idx) == list(range(len(symbols)))  # no candidate maps two atoms onto one


def test_mapping_search_is_bounded(monkeypatch):
    """The total number of alignments tried per solve is capped, whatever the symmetry."""
    from qumol import puzzles

    p = puzzles.load()["se100-benzene"]
    symbols, x, bonds = _shuffled(p, 4)
    assert sum(1 for _ in puzzles._mappings(p, symbols, bonds, x)) == 12  # D6h: 12 heavy-atom matches
    monkeypatch.setattr(puzzles, "MAX_FITS", 5)
    assert sum(1 for _ in puzzles._mappings(p, symbols, bonds, x)) == 5


def test_harder_puzzles_score_more():
    from qumol import puzzles
    assert [puzzles.difficulty(h) for h in (1, 2, 3, 4, 5, 6, 10, 14)] == [1, 1, 2, 3, 4, 5, 5, 5]
    easy = puzzles.score(0.1, 30, 5, heavy=1)
    hard = puzzles.score(0.1, 30, 5, heavy=6)
    assert len(easy) == 2 and hard[-1][0] == "Difficulty bonus"
    base = sum(l[1] for l in easy)
    assert sum(l[1] for l in hard) == base + round(base * 2)  # x3 at level 5
    assert puzzles.public(next(iter(puzzles.load().values())))["difficulty"] in range(1, 6)
