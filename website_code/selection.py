"""Choose which satellite the detail panel opens on."""
import pandas as pd

FALLBACK = ("GPS", 1)
RECENT = pd.Timedelta(minutes=10)


def pick_default_satellite(df, min_elev=30):
    """Return (system, prn) for a satellite in view now.

    Prefers dual-frequency rows (S4 L2 and TEC present) from the last ten
    minutes, then the highest elevation, so the panel does not open on a
    satellite that has just set and shows an empty plot.
    """
    if df is None or df.empty or "datetime" not in df.columns:
        return FALLBACK
    recent = df[df["datetime"] >= df["datetime"].max() - RECENT].copy()
    recent["elev"] = pd.to_numeric(recent.get("elev"), errors="coerce")
    recent = recent.dropna(subset=["system", "prn", "elev"])
    if recent.empty:
        return FALLBACK
    dual = recent
    for col in ("s4_f2", "TEC"):
        if col in dual.columns:
            dual = dual[dual[col].notna()]
    for pool in (dual[dual["elev"] >= min_elev], recent[recent["elev"] >= min_elev], recent):
        if not pool.empty:
            best = pool.loc[pool["elev"].idxmax()]
            return best["system"], int(best["prn"])
    return FALLBACK
