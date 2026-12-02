#!/usr/bin/env python3
"""Build the offline Taiwan administrative-area JSON asset from NLSC shapefiles."""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import shapefile
from shapely import point_on_surface
from shapely.geometry import shape
from shapely.geometry.base import BaseGeometry
from shapely.ops import unary_union
from shapely.validation import make_valid


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUTPUT_DIR = ROOT / "flutter_ui" / "assets" / "data"
OUTPUT_FILENAME = "admin_areas_tw.json"

EXPECTED_COUNTY_COUNT = 22
REP_MIN_LAT = 21.0
REP_MAX_LAT = 27.0
REP_MIN_LON = 118.0
REP_MAX_LON = 123.0
# Bounds accommodate distant offshore territories included in NLSC town/village
# MultiPolygons (Taiping/Dongsha in 高雄市旗津區; Diaoyutai in 宜蘭縣頭城鎮/大溪里).
BOUNDS_MIN_LAT = 10.0
BOUNDS_MAX_LAT = 27.0
BOUNDS_MIN_LON = 114.0
BOUNDS_MAX_LON = 125.0


@dataclass(frozen=True)
class BuildStats:
    counties: int
    towns: int
    villages: int
    skipped_empty_villages: int
    merged_town_supplements: int
    added_town_supplements: int
    merged_village_supplements: int
    added_village_supplements: int


@dataclass
class _GroupedArea:
    county_code: str
    town_code: str
    village_code: str
    county_name: str
    town_name: str
    village_name: str | None
    geometries: list[BaseGeometry]


def _read_cpg_encoding(shp_path: Path) -> str:
    for candidate in (shp_path.with_suffix(".CPG"), shp_path.with_suffix(".cpg")):
        if candidate.is_file():
            encoding = candidate.read_text(encoding="ascii").strip()
            if encoding:
                return encoding
    return "utf-8"


def _find_shapefiles(
    directory: Path, main_pattern: str, kind: str
) -> tuple[Path, list[Path]]:
    if not directory.is_dir():
        raise FileNotFoundError(f"{kind} shapefile directory not found: {directory}")

    main_files = sorted(directory.glob(main_pattern))
    if not main_files:
        raise FileNotFoundError(
            f"No {kind} main shapefile matching {main_pattern!r} found in {directory}"
        )
    if len(main_files) > 1:
        names = ", ".join(path.name for path in main_files)
        raise ValueError(
            f"Ambiguous {kind} main shapefiles matching {main_pattern!r} "
            f"in {directory}: {names}"
        )
    main_file = main_files[0]

    supplements = sorted(
        path
        for path in directory.glob("*.shp")
        if path != main_file and "sanhe" in path.stem.lower()
    )
    return main_file, supplements


def _repair_geometry(geometry: BaseGeometry, source: str) -> BaseGeometry:
    if geometry.is_empty:
        raise ValueError(f"Empty geometry in {source}")
    if not geometry.is_valid:
        geometry = make_valid(geometry)
    if not geometry.is_valid:
        geometry = geometry.buffer(0)
    if geometry.is_empty or not geometry.is_valid:
        raise ValueError(f"Unable to repair invalid geometry in {source}")
    return geometry


def _required_field(record: dict[str, Any], field: str, source: str) -> str:
    value = str(record.get(field, "") or "").strip()
    if not value:
        raise ValueError(f"Missing {field} in {source}")
    return value


def _iter_shapefile_records(
    path: Path,
) -> list[tuple[dict[str, Any], BaseGeometry, str]]:
    encoding = _read_cpg_encoding(path)
    items: list[tuple[dict[str, Any], BaseGeometry, str]] = []
    with shapefile.Reader(str(path), encoding=encoding) as reader:
        for index, shape_record in enumerate(reader.iterShapeRecords(), start=1):
            source = f"{path.name} record {index}"
            record = shape_record.record.as_dict()
            if shape_record.shape.shapeType == shapefile.NULL:
                raise ValueError(f"Null geometry in {source}")
            geometry = _repair_geometry(
                shape(shape_record.shape.__geo_interface__), source
            )
            items.append((record, geometry, source))
    return items


def _add_or_merge_area(
    groups: dict[str, _GroupedArea],
    *,
    code: str,
    county_code: str,
    town_code: str,
    village_code: str,
    county_name: str,
    town_name: str,
    village_name: str | None,
    geometry: BaseGeometry,
    source: str,
) -> bool:
    """Add geometry to groups keyed by code. Returns True if merged into existing."""
    existing = groups.get(code)
    if existing is None:
        groups[code] = _GroupedArea(
            county_code=county_code,
            town_code=town_code,
            village_code=village_code,
            county_name=county_name,
            town_name=town_name,
            village_name=village_name,
            geometries=[geometry],
        )
        return False

    if (
        existing.county_code != county_code
        or existing.town_code != town_code
        or existing.county_name != county_name
        or existing.town_name != town_name
        or existing.village_name != village_name
    ):
        raise ValueError(
            f"Conflicting metadata for code {code} in {source}: "
            f"{(county_code, town_code, county_name, town_name, village_name)!r} != "
            f"{(existing.county_code, existing.town_code, existing.county_name, existing.town_name, existing.village_name)!r}"
        )
    existing.geometries.append(geometry)
    return True


def _geometry_to_row(area: _GroupedArea) -> list[Any]:
    label = f"{area.county_name}{area.town_name}{area.village_name or ''}"
    geometry = (
        area.geometries[0]
        if len(area.geometries) == 1
        else unary_union(area.geometries)
    )
    geometry = _repair_geometry(geometry, label)

    point = point_on_surface(geometry)
    if not geometry.covers(point):
        raise ValueError(
            f"Representative point {point.wkt} does not lie on geometry for {label}"
        )

    rep_lon = point.x
    rep_lat = point.y
    if not (
        REP_MIN_LAT <= rep_lat <= REP_MAX_LAT
        and REP_MIN_LON <= rep_lon <= REP_MAX_LON
    ):
        raise ValueError(
            f"Representative point out of Taiwan range for {label}: "
            f"lat={rep_lat}, lon={rep_lon}"
        )

    min_lon, min_lat, max_lon, max_lat = geometry.bounds
    if not (
        BOUNDS_MIN_LAT <= min_lat <= max_lat <= BOUNDS_MAX_LAT
        and BOUNDS_MIN_LON <= min_lon <= max_lon <= BOUNDS_MAX_LON
    ):
        raise ValueError(
            f"Bounds out of allowed range for {label}: "
            f"lat=[{min_lat}, {max_lat}], lon=[{min_lon}, {max_lon}]"
        )
    if not (min_lat <= rep_lat <= max_lat and min_lon <= rep_lon <= max_lon):
        raise ValueError(
            f"Representative point outside geometry bounds for {label}"
        )

    return [
        area.county_name,
        area.town_name,
        area.village_name,
        round(rep_lat, 5),
        round(rep_lon, 5),
        round(min_lat, 5),
        round(min_lon, 5),
        round(max_lat, 5),
        round(max_lon, 5),
    ]


def build_admin_areas(
    town_dir: Path,
    village_dir: Path,
    *,
    expected_county_count: int | None = EXPECTED_COUNTY_COUNT,
) -> tuple[list[list[Any]], BuildStats]:
    town_main, town_supplements = _find_shapefiles(
        town_dir, "TOWN_MOI_*.shp", "Town"
    )
    village_main, village_supplements = _find_shapefiles(
        village_dir, "VILLAGE_NLSC_*.shp", "Village"
    )

    town_groups: dict[str, _GroupedArea] = {}
    for record, geometry, source in _iter_shapefile_records(town_main):
        town_code = _required_field(record, "TOWNCODE", source)
        _add_or_merge_area(
            town_groups,
            code=town_code,
            county_code=_required_field(record, "COUNTYCODE", source),
            town_code=town_code,
            village_code="",
            county_name=_required_field(record, "COUNTYNAME", source),
            town_name=_required_field(record, "TOWNNAME", source),
            village_name=None,
            geometry=geometry,
            source=source,
        )

    merged_town_supplements = 0
    added_town_supplements = 0
    for supplement in town_supplements:
        for record, geometry, source in _iter_shapefile_records(supplement):
            town_code = _required_field(record, "TOWNCODE", source)
            merged = _add_or_merge_area(
                town_groups,
                code=town_code,
                county_code=_required_field(record, "COUNTYCODE", source),
                town_code=town_code,
                village_code="",
                county_name=_required_field(record, "COUNTYNAME", source),
                town_name=_required_field(record, "TOWNNAME", source),
                village_name=None,
                geometry=geometry,
                source=source,
            )
            if merged:
                merged_town_supplements += 1
            else:
                added_town_supplements += 1

    village_groups: dict[str, _GroupedArea] = {}
    skipped_empty_villages = 0
    for record, geometry, source in _iter_shapefile_records(village_main):
        village_name = str(record.get("VILLNAME", "") or "").strip()
        if not village_name:
            skipped_empty_villages += 1
            continue
        village_code = _required_field(record, "VILLCODE", source)
        _add_or_merge_area(
            village_groups,
            code=village_code,
            county_code=_required_field(record, "COUNTYCODE", source),
            town_code=_required_field(record, "TOWNCODE", source),
            village_code=village_code,
            county_name=_required_field(record, "COUNTYNAME", source),
            town_name=_required_field(record, "TOWNNAME", source),
            village_name=village_name,
            geometry=geometry,
            source=source,
        )

    merged_village_supplements = 0
    added_village_supplements = 0
    for supplement in village_supplements:
        for record, geometry, source in _iter_shapefile_records(supplement):
            village_name = str(record.get("VILLNAME", "") or "").strip()
            if not village_name:
                skipped_empty_villages += 1
                continue
            village_code = _required_field(record, "VILLCODE", source)
            merged = _add_or_merge_area(
                village_groups,
                code=village_code,
                county_code=_required_field(record, "COUNTYCODE", source),
                town_code=_required_field(record, "TOWNCODE", source),
                village_code=village_code,
                county_name=_required_field(record, "COUNTYNAME", source),
                town_name=_required_field(record, "TOWNNAME", source),
                village_name=village_name,
                geometry=geometry,
                source=source,
            )
            if merged:
                merged_village_supplements += 1
            else:
                added_village_supplements += 1

    counties = {area.county_name for area in town_groups.values()}
    if expected_county_count is not None and len(counties) != expected_county_count:
        raise ValueError(
            f"Expected {expected_county_count} counties, found {len(counties)}"
        )

    town_keys = {
        (area.county_name, area.town_name) for area in town_groups.values()
    }
    for village in village_groups.values():
        if (village.county_name, village.town_name) not in town_keys:
            raise ValueError(
                "Village references unknown town: "
                f"{village.county_name} {village.town_name} {village.village_name}"
            )

    all_areas = sorted(
        [*town_groups.values(), *village_groups.values()],
        key=lambda area: (
            area.county_code,
            area.town_code,
            0 if area.village_name is None else 1,
            area.village_code,
        ),
    )

    rows: list[list[Any]] = []
    seen_keys: set[tuple[str, str, str | None]] = set()
    for area in all_areas:
        key = (area.county_name, area.town_name, area.village_name)
        if key in seen_keys:
            raise ValueError(f"Duplicate administrative area key: {key!r}")
        seen_keys.add(key)
        rows.append(_geometry_to_row(area))

    stats = BuildStats(
        counties=len(counties),
        towns=len(town_groups),
        villages=len(village_groups),
        skipped_empty_villages=skipped_empty_villages,
        merged_town_supplements=merged_town_supplements,
        added_town_supplements=added_town_supplements,
        merged_village_supplements=merged_village_supplements,
        added_village_supplements=added_village_supplements,
    )
    return rows, stats


def _serialize_rows(rows: list[list[Any]]) -> str:
    return json.dumps(rows, ensure_ascii=False, separators=(",", ":")) + "\n"


def _write_asset(output_dir: Path, filename: str, payload: str) -> None:
    output_dir.mkdir(parents=True, exist_ok=True)
    path = output_dir / filename
    temporary = path.with_name(f".{path.name}.tmp")
    if temporary.exists():
        raise FileExistsError(f"Temporary output already exists: {temporary}")
    try:
        temporary.write_text(payload, encoding="utf-8", newline="\n")
        temporary.replace(path)
    finally:
        if temporary.exists():
            temporary.unlink()


def build(
    town_dir: Path,
    village_dir: Path,
    output_dir: Path,
    *,
    check_only: bool,
    overwrite: bool,
    expected_county_count: int | None = EXPECTED_COUNTY_COUNT,
) -> BuildStats:
    rows, stats = build_admin_areas(
        town_dir,
        village_dir,
        expected_county_count=expected_county_count,
    )
    payload = _serialize_rows(rows)
    byte_size = len(payload.encode("utf-8"))

    target = output_dir / OUTPUT_FILENAME
    if target.exists() and not overwrite and not check_only:
        raise FileExistsError(
            f"Refusing to overwrite existing file; pass --overwrite: {target}"
        )

    print(
        f"{OUTPUT_FILENAME}: {len(rows):,} rows "
        f"({stats.counties} counties, {stats.towns:,} towns, {stats.villages:,} villages)"
    )
    print(f"skipped empty-name villages: {stats.skipped_empty_villages:,}")
    print(
        "supplements: "
        f"towns merged={stats.merged_town_supplements}, added={stats.added_town_supplements}; "
        f"villages merged={stats.merged_village_supplements}, added={stats.added_village_supplements}"
    )
    print(f"output size: {byte_size:,} bytes ({byte_size / 1024:.1f} KiB)")

    if not check_only:
        _write_asset(output_dir, OUTPUT_FILENAME, payload)

    return stats


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--town-dir",
        type=Path,
        required=True,
        help="Directory containing TOWN_MOI_*.shp and optional *Sanhe*.shp supplement",
    )
    parser.add_argument(
        "--village-dir",
        type=Path,
        required=True,
        help="Directory containing VILLAGE_NLSC_*.shp and optional *Sanhe*.shp supplement",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=DEFAULT_OUTPUT_DIR,
        help=f"Output directory (default: {DEFAULT_OUTPUT_DIR})",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Build and validate records without writing output files",
    )
    parser.add_argument(
        "--overwrite",
        action="store_true",
        help="Replace the existing JSON output after all inputs validate",
    )
    args = parser.parse_args()

    try:
        build(
            args.town_dir,
            args.village_dir,
            args.output_dir,
            check_only=args.check,
            overwrite=args.overwrite,
        )
    except (OSError, UnicodeError, ValueError, shapefile.ShapefileException) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
