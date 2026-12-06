"""Adapter for any ASE calculator (ML potentials such as UMA, or EMT for testing).

Energies are in eV. The geometry-skill scale of 0.087 eV per atom matches the
toy force field's 2 kcal/mol per atom.
"""

from __future__ import annotations

import copy
import logging
import os
import shutil
import sysconfig
import threading
from collections import OrderedDict

import numpy as np

from ..chem import Molecule
from . import Calculator, OptResult, register


def _optimizer_name() -> str:
    name = os.environ.get("QUMOL_OPTIMIZER", "BFGS")
    return name if name in ("BFGS", "LBFGS", "FIRE") else "BFGS"


class _Serialized:
    """One shared ASE calculator, called by one thread at a time.

    ASE calculators keep their last results on the object, so each call (which checks
    the atoms, computes if needed and copies the results out) holds the lock. The rest of
    an optimization (optimizer steps, the toy force field prerelax) runs in parallel."""

    def __init__(self, calc, lock):
        self._calc, self._lock = calc, lock

    def __getattr__(self, name):
        attr = getattr(self._calc, name)
        if not callable(attr):
            return attr

        def locked(*args, **kwargs):
            with self._lock:
                return attr(*args, **kwargs)

        return locked


class ASECalculator(Calculator):
    kind = "mlip"
    energy_unit = "eV"
    skill_scale = 0.087
    needs_bonds = False
    fmax_target = 0.05
    max_steps = 300
    nudge_steps = 40  # the saddle-point check only needs a short re-optimization

    def __init__(self, name: str, version: str, factory, kind: str = "mlip", params: dict | None = None):
        self.name, self.kind = name, kind
        self._version = version
        self.optimizer = _optimizer_name()  # read once, so the version and the runs agree
        self._factory = factory
        self._calc = None
        self._pool = None  # set when the backend keeps a model per composition
        self._params = params or {}
        self._lock = threading.RLock()

    @property
    def version(self) -> str:
        # Methods are keyed by name + version, so results from another optimizer get their
        # own method row (BFGS, the default, keeps the plain model version).
        return self._version if self.optimizer == "BFGS" else f"{self._version}+{self.optimizer}"

    def params(self):
        return {**self._params, "optimizer": self.optimizer, "fmax": self.fmax_target}

    @property
    def calc(self):
        """One shared ASE calculator. A backend with ``calculator_for`` (the per-composition
        UMA pool) is wrapped so the shared one still works for any molecule."""
        with self._lock:
            if self._calc is None:
                backend = self._factory()
                if hasattr(backend, "calculator_for"):
                    self._pool = backend
                    backend = _PerComposition(backend)
                self._calc = _Serialized(backend, self._lock)
            return self._calc

    def _atoms(self, mol: Molecule, coords):
        from ase import Atoms

        at = Atoms(symbols=mol.symbols, positions=np.asarray(coords, dtype=float))
        at.info.update({"charge": 0, "spin": mol.multiplicity})  # UMA's omol task reads these
        calc = self.calc
        # With a pool, each composition has its own model and lock, so optimizations of
        # different molecules run in parallel instead of taking turns on one model.
        at.calc = self._pool.calculator_for(at) if self._pool is not None else calc
        return at

    def _relax(self, atoms, max_steps, record=None, info=None, stage=None, on_step=None):
        # Each optimizer step is one model call, so the optimizer choice dominates the cost
        # with an ML potential. BFGS needs far fewer steps than FIRE for small molecules.
        from ase import optimize

        opt_cls = {"BFGS": optimize.BFGS, "LBFGS": optimize.LBFGS, "FIRE": optimize.FIRE}[self.optimizer]
        opt = opt_cls(atoms, logfile=None, maxstep=0.2)
        if record is not None:
            def observe():  # runs after forces are computed, so energy and forces are cached
                record.append(atoms.get_positions().copy())
                if info is not None:
                    f = atoms.get_forces()
                    info.append((stage or self.name, opt.nsteps, float(atoms.get_potential_energy()),
                                 float(np.linalg.norm(f, axis=1).max())))
                    if on_step:
                        on_step(record[-1], info[-1])
            opt.attach(observe, interval=1)
        conv = opt.run(fmax=self.fmax_target, steps=max_steps)
        f = atoms.get_forces()
        return float(atoms.get_potential_energy()), float(np.linalg.norm(f, axis=1).max()), bool(conv), opt.nsteps

    def optimize(self, mol: Molecule, seed: int = 0, on_step=None) -> OptResult:
        from ase.constraints import FixAtoms

        at = self._atoms(mol, mol.coords)
        heavy = [i for i, s in enumerate(mol.symbols) if s != "H"]
        if len(heavy) < len(mol.symbols):
            at.set_constraint(FixAtoms(indices=heavy))
            self._relax(at, 100)
            at.set_constraint()
        coords_input = at.get_positions().copy()
        e_input = float(at.get_potential_energy())
        frames = [coords_input.copy()]
        info = [("input", 0, e_input, float(np.linalg.norm(at.get_forces(), axis=1).max()))]
        if on_step:
            on_step(coords_input, info[0])
        stages = []
        # Cheap head start: relax with the toy force field first, then let the ML potential
        # finish. Saves model calls and keeps a rough hand-built structure from flying apart
        # in the first large ML steps. Skipped if the force field itself breaks the structure.
        ff_steps = 0
        if os.environ.get("QUMOL_PRERELAX", "toyff") == "toyff":
            from ..chem import structure_intact
            from .toyff import ToyFF

            ff = ToyFF()
            ff.build(mol)
            y = coords_input.copy()
            ff_frames, ff_info = [], []
            e0_ff, _ = ff.energy_grad(y)
            e1_ff, _, ff_conv, ff_steps = ff.fire(y, max_steps=1500, record=ff_frames, info=ff_info,
                                                  stage="toy force field", on_step=on_step)
            used = structure_intact(mol, y)
            stages.append({"name": "toy force field", "steps": int(ff_steps), "e_start": float(e0_ff),
                           "e_end": float(e1_ff), "unit": ff.energy_unit, "converged": bool(ff_conv),
                           "used": bool(used)})
            if used:
                frames.extend(ff_frames)
                info.extend(ff_info)
                at.set_positions(y)
            else:
                ff_steps = 0
        e_start = float(at.get_potential_energy())
        E, fmax, conv, n = self._relax(at, self.max_steps, record=frames, info=info, stage=self.name,
                                       on_step=on_step)
        stages.append({"name": self.name, "steps": int(n), "e_start": e_start, "e_end": float(E),
                       "unit": self.energy_unit, "converged": bool(conv)})
        x = at.get_positions().copy()
        if not np.array_equal(frames[-1], x):  # the observer usually recorded it already
            frames.append(x.copy())
            info.append((self.name, int(n), float(E), float(fmax)))
        rng = np.random.default_rng(seed)
        at2 = self._atoms(mol, x + rng.uniform(-0.03, 0.03, size=x.shape))
        E2, fmax2, conv2, n2 = self._relax(at2, self.nudge_steps)
        saddle = E2 < E - 0.002
        stages.append({"name": "saddle check", "steps": int(n2), "e_start": float(E), "e_end": float(E2),
                       "unit": self.energy_unit, "converged": bool(conv2), "saddle": bool(saddle)})
        if saddle:
            x, E, fmax, conv = at2.get_positions().copy(), E2, fmax2, conv2
            frames.append(x.copy())
            info.append(("saddle check", int(n2), float(E), float(fmax)))
            if on_step:
                on_step(x, info[-1])
        return OptResult(
            e_input=e_input, e_opt=E, coords_input=coords_input, coords_opt=x,
            fmax=fmax, converged=conv, saddle=bool(saddle), n_steps=int(n), frames=frames,
            prerelax_steps=int(ff_steps), frame_info=info, stages=stages,
        )


def _emt():
    from ase.calculators.emt import EMT

    return EMT()


def _can_compile() -> bool:
    """torch.compile on the CPU builds C++ at run time: it needs a compiler and Python.h."""
    cxx = shutil.which(os.environ.get("CXX") or "g++")
    header = os.path.exists(os.path.join(sysconfig.get_paths()["include"], "Python.h"))
    return bool(cxx) and header


def set_torch_threads(device: str = "cpu") -> None:
    """Threads per model call. QuMol's molecules are tiny (at most 60 atoms), so a call is many
    small operations that don't split well: on an Apple M5, 1 thread was fastest for UMA
    and as fast as 4 for ANI, and it leaves the other cores to parallel optimizations."""
    n = os.environ.get("QUMOL_TORCH_THREADS", "1" if device == "cpu" else "")
    if n:
        import torch

        torch.set_num_threads(int(n))


class _MergedPool:
    """UMA with its mixture of experts merged for one composition (elements, charge, spin).

    UMA mixes its expert weights by composition; merging them once makes every call 1.2-2.3x
    faster on a CPU (13 vs 29 ms for ethanol), with the same energies and forces (within
    1e-6). fairchem merges only for a fixed composition and otherwise falls back to the
    unmerged model for good, which is what QuMol's stream of different molecules did. So
    each composition gets its own merged copy (about 0.2 s to make, 25 MB to keep), and the
    most recent ones are kept for players who build isomers."""

    def __init__(self, base, task: str = "omol", size: int = 8, make_calc=None):
        self._base, self._task, self._size = base, task, size  # base: never called, never merged
        self._make_calc = make_calc
        self._entries: OrderedDict = OrderedDict()
        self._lock = threading.Lock()

    @staticmethod
    def key(atoms) -> tuple:
        return (tuple(sorted(int(z) for z in atoms.numbers)), int(atoms.info.get("charge", 0)),
                int(atoms.info.get("spin", 1)))

    def calculator_for(self, atoms):
        """The shared calculator for this composition, serialized by its own lock."""
        k = self.key(atoms)
        with self._lock:
            if k in self._entries:
                self._entries.move_to_end(k)
                return self._entries[k]
            if self._make_calc is None:
                from fairchem.core import FAIRChemCalculator

                self._make_calc = lambda unit: FAIRChemCalculator(unit, task_name=self._task)
            # The copy merges itself on its first call. Its full-size copy of the experts
            # lives only until then (merged: 6 M parameters instead of 291 M).
            entry = _Serialized(self._make_calc(copy.deepcopy(self._base)), threading.RLock())
            self._entries[k] = entry
            while len(self._entries) > self._size:
                self._entries.popitem(last=False)  # still usable by whoever holds it
            return entry


_per_composition_cls = None


def _PerComposition(pool):
    """An ASE calculator for any molecule: each call goes to its composition's model."""
    global _per_composition_cls
    if _per_composition_cls is None:
        from ase.calculators.calculator import Calculator as AseCalculator, all_changes

        class PerComposition(AseCalculator):
            implemented_properties = ["energy", "forces"]

            def __init__(self, pool):
                super().__init__()
                self.pool = pool

            def calculate(self, atoms=None, properties=("energy",), system_changes=all_changes):
                super().calculate(atoms, properties, system_changes)
                a = self.atoms.copy()  # keeps info (charge, spin)
                a.calc = self.pool.calculator_for(a)
                self.results = {"energy": a.get_potential_energy(), "forces": a.get_forces().copy()}

        _per_composition_cls = PerComposition
    return _per_composition_cls(pool)


def _uma():
    # Requires: pip install fairchem-core, plus access to the UMA weights on Hugging Face.
    from fairchem.core import FAIRChemCalculator, pretrained_mlip

    model = os.environ.get("QUMOL_UMA_MODEL", "uma-s-1p2p1")
    device = os.environ.get("QUMOL_DEVICE", "cpu")
    set_torch_threads(device)
    # "merged" (the CPU default): a merged model per composition, see _MergedPool.
    # fairchem's "default" uses UMA Nitro on NVIDIA GPUs (compute capability 8.x+), and on a
    # CPU merges and compiles for the first composition only, then falls back to the plain
    # model; "batch" never merges or compiles. Benchmark with scripts/bench_uma.py.
    settings = os.environ.get("QUMOL_UMA_SETTINGS", "auto")
    if settings == "auto":
        settings = "merged" if device == "cpu" else "default"
    if settings == "merged":
        from fairchem.core.units.mlip_unit.api.inference import InferenceSettings

        merged = InferenceSettings(activation_checkpointing=False, merge_mole=True, compile=False)
        return _MergedPool(pretrained_mlip.get_predict_unit(model, inference_settings=merged, device=device))
    if settings == "default" and device == "cpu" and not _can_compile():
        # Otherwise every optimization fails with an InductorError (InvalidCxxCompiler or a
        # missing Python.h). "batch" doesn't compile: slower, but it works.
        logging.getLogger("qumol").warning(
            "No C++ compiler or Python headers, so UMA can't be compiled: using inference "
            "settings 'batch'. Install g++ and python3-dev for the faster compiled model.")
        settings = "batch"
    predictor = pretrained_mlip.get_predict_unit(model, inference_settings=settings, device=device)
    return FAIRChemCalculator(predictor, task_name="omol")


# EMT is a crude metal potential; it is here only to test the ASE path end to end.
register("emt")(lambda: ASECalculator("emt", "ase", _emt, kind="test"))
register("uma")(
    lambda: ASECalculator(
        "uma", os.environ.get("QUMOL_UMA_MODEL", "uma-s-1p2p1"), _uma, params={"task": "omol"}
    )
)
