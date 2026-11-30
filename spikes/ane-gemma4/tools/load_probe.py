"""Try to load each function of a Core ML package under several compute-unit settings.

Usage: python load_probe.py PACKAGE_OR_MLMODELC [FUNCTION ...]
Prints load time or the error, and for loaded models the compute-plan device counts
(MLComputePlan's preferred device per op: an estimate, not observed dispatch).
"""

import sys
import time

import coremltools as ct


def plan_counts(path: str, units, function: str | None) -> str:
    try:
        from coremltools.models.compute_plan import MLComputePlan
        plan = MLComputePlan.load_from_path(path=path, compute_units=units)
        program = plan.model_structure.program
        counts: dict[str, int] = {}
        for name, fn in program.functions.items():
            if function and name != function:
                continue
            for op in fn.block.operations:
                usage = plan.get_compute_device_usage_for_mlprogram_operation(op)
                device = type(usage.preferred_compute_device).__name__ if usage else "none"
                counts[device] = counts.get(device, 0) + 1
        return str(counts)
    except Exception as e:  # noqa: BLE001 - diagnostic tool
        return f"plan unavailable: {e}"


def main() -> None:
    path = sys.argv[1]
    functions = sys.argv[2:] or [None]
    for units in (ct.ComputeUnit.CPU_AND_NE, ct.ComputeUnit.CPU_ONLY):
        for fn in functions:
            t = time.time()
            try:
                kwargs = {"compute_units": units}
                if fn:
                    kwargs["function_name"] = fn
                if path.endswith(".mlmodelc"):
                    ct.models.CompiledMLModel(path, **kwargs)
                else:
                    ct.models.MLModel(path, **kwargs)
                status = f"loaded in {time.time() - t:.1f}s"
            except Exception as e:  # noqa: BLE001
                status = f"FAILED after {time.time() - t:.1f}s: {str(e)[:300]}"
            print(f"{units.name:12s} fn={fn} {status}")
            if path.endswith(".mlmodelc"):
                print(f"   plan: {plan_counts(path, units, fn)}")


if __name__ == "__main__":
    main()
