import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

import shapefile
from shapely.geometry import Point, Polygon

sys.path.insert(0, str(Path(__file__).resolve().parent))

import build_admin_areas as builder


def _write_town_shapefile(
    path: Path, records: list[tuple[dict[str, str], list[list[list[float]]]]]
) -> None:
    with shapefile.Writer(str(path), shapeType=shapefile.POLYGON, encoding="utf-8") as writer:
        writer.field("TOWNID", "C", 16)
        writer.field("TOWNCODE", "C", 16)
        writer.field("COUNTYNAME", "C", 32)
        writer.field("TOWNNAME", "C", 32)
        writer.field("TOWNENG", "C", 64)
        writer.field("COUNTYID", "C", 8)
        writer.field("COUNTYCODE", "C", 16)
        for attrs, rings in records:
            writer.poly(rings)
            writer.record(
                attrs.get("TOWNID", "A01"),
                attrs["TOWNCODE"],
                attrs["COUNTYNAME"],
                attrs["TOWNNAME"],
                attrs.get("TOWNENG", ""),
                attrs.get("COUNTYID", "A"),
                attrs["COUNTYCODE"],
            )
    path.with_suffix(".CPG").write_text("UTF-8", encoding="ascii")


def _write_village_shapefile(
    path: Path, records: list[tuple[dict[str, str], list[list[list[float]]]]]
) -> None:
    with shapefile.Writer(str(path), shapeType=shapefile.POLYGON, encoding="utf-8") as writer:
        writer.field("VILLCODE", "C", 24)
        writer.field("COUNTYNAME", "C", 32)
        writer.field("TOWNNAME", "C", 32)
        writer.field("VILLNAME", "C", 32)
        writer.field("VILLENG", "C", 64)
        writer.field("COUNTYID", "C", 8)
        writer.field("COUNTYCODE", "C", 16)
        writer.field("TOWNID", "C", 16)
        writer.field("TOWNCODE", "C", 16)
        writer.field("NOTE", "C", 32)
        for attrs, rings in records:
            writer.poly(rings)
            writer.record(
                attrs["VILLCODE"],
                attrs["COUNTYNAME"],
                attrs["TOWNNAME"],
                attrs.get("VILLNAME", ""),
                attrs.get("VILLENG", ""),
                attrs.get("COUNTYID", "A"),
                attrs["COUNTYCODE"],
                attrs.get("TOWNID", "A01"),
                attrs["TOWNCODE"],
                attrs.get("NOTE", ""),
            )
    path.with_suffix(".CPG").write_text("UTF-8", encoding="ascii")


def _box_ring(min_lon: float, min_lat: float, max_lon: float, max_lat: float) -> list[list[float]]:
    return [
        [min_lon, min_lat],
        [min_lon, max_lat],
        [max_lon, max_lat],
        [max_lon, min_lat],
        [min_lon, min_lat],
    ]


class AdminAreasBuilderTests(unittest.TestCase):
    def test_point_on_surface_lies_inside_concave_u_shaped_polygon_when_centroid_is_outside(
        self,
    ):
        # U-shaped concave polygon in Taipei area whose centroid falls inside the hollow notch.
        u_ring = [
            [121.50, 25.00],
            [121.50, 25.10],
            [121.52, 25.10],
            [121.52, 25.02],
            [121.58, 25.02],
            [121.58, 25.10],
            [121.60, 25.10],
            [121.60, 25.00],
            [121.50, 25.00],
        ]
        polygon = Polygon(u_ring)
        self.assertFalse(polygon.covers(polygon.centroid))

        area = builder._GroupedArea(
            county_code="63000",
            town_code="63000030",
            village_code="",
            county_name="臺北市",
            town_name="大安區",
            village_name=None,
            geometries=[polygon],
        )
        row = builder._geometry_to_row(area)

        rep_point = Point(row[4], row[3])
        self.assertTrue(polygon.covers(rep_point))
        self.assertEqual(row[5:], [25.0, 121.5, 25.1, 121.6])

    def test_merges_exclave_supplement_skips_empty_villages_and_formats_rows(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            town_dir.mkdir()
            village_dir.mkdir()

            main_ring = _box_ring(120.625686, 22.624627, 120.750918, 22.714212)
            exclave_ring = _box_ring(120.588067, 22.700001, 120.610023, 22.717004)

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                        },
                        [main_ring],
                    ),
                ],
            )
            _write_town_shapefile(
                town_dir / "Town_Majia_Sanhe.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                        },
                        [exclave_ring],
                    ),
                ],
            )

            _write_village_shapefile(
                village_dir / "VILLAGE_NLSC_1151126.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "VILLCODE": "10013280001",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                            "VILLNAME": "北葉村",
                        },
                        [_box_ring(120.6401234, 22.6901234, 120.6609876, 22.7109876)],
                    ),
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "VILLCODE": "10013280S01",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                            "VILLNAME": "",
                            "NOTE": "未編定村里",
                        },
                        [_box_ring(120.63, 22.63, 120.64, 22.64)],
                    ),
                ],
            )
            _write_village_shapefile(
                village_dir / "Village_Sanhe.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "VILLCODE": "10013280006",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                            "VILLNAME": "三和村",
                        },
                        [exclave_ring],
                    ),
                ],
            )

            rows, stats = builder.build_admin_areas(
                town_dir, village_dir, expected_county_count=None
            )

            self.assertEqual(stats.counties, 1)
            self.assertEqual(stats.towns, 1)
            self.assertEqual(stats.villages, 2)
            self.assertEqual(stats.skipped_empty_villages, 1)
            self.assertEqual(stats.merged_town_supplements, 1)
            self.assertEqual(stats.added_town_supplements, 0)
            self.assertEqual(stats.merged_village_supplements, 0)
            self.assertEqual(stats.added_village_supplements, 1)

            self.assertEqual(len(rows), 3)
            # Town row first, followed by villages sorted by VILLCODE.
            self.assertEqual(rows[0][:3], ["屏東縣", "瑪家鄉", None])
            self.assertEqual(rows[1][:3], ["屏東縣", "瑪家鄉", "北葉村"])
            self.assertEqual(rows[2][:3], ["屏東縣", "瑪家鄉", "三和村"])

            # Merged town bounds span both main and Sanhe exclave, rounded to 5 decimals.
            self.assertEqual(
                rows[0][5:],
                [22.62463, 120.58807, 22.717, 120.75092],
            )
            # Every numeric coordinate is rounded to at most 5 decimal places.
            for row in rows:
                self.assertEqual(len(row), 9)
                for value in row[3:]:
                    self.assertEqual(value, round(value, 5))

    def test_rejects_duplicate_area_keys_with_different_codes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            town_dir.mkdir()
            village_dir.mkdir()

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                        },
                        [_box_ring(121.52, 25.01, 121.56, 25.05)],
                    ),
                ],
            )
            _write_village_shapefile(
                village_dir / "VILLAGE_NLSC_1151126.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "VILLCODE": "63000030001",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                            "VILLNAME": "重複里",
                        },
                        [_box_ring(121.52, 25.01, 121.53, 25.02)],
                    ),
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "VILLCODE": "63000030002",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                            "VILLNAME": "重複里",
                        },
                        [_box_ring(121.53, 25.02, 121.54, 25.03)],
                    ),
                ],
            )

            with self.assertRaisesRegex(ValueError, "Duplicate administrative area key"):
                builder.build_admin_areas(
                    town_dir, village_dir, expected_county_count=None
                )

    def test_rejects_wrong_county_count_and_orphan_village(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            town_dir.mkdir()
            village_dir.mkdir()

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                        },
                        [_box_ring(121.52, 25.01, 121.56, 25.05)],
                    ),
                ],
            )
            _write_village_shapefile(
                village_dir / "VILLAGE_NLSC_1151126.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000999",
                            "VILLCODE": "63000999001",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "不存在區",
                            "VILLNAME": "某里",
                        },
                        [_box_ring(121.52, 25.01, 121.53, 25.02)],
                    ),
                ],
            )

            with self.assertRaisesRegex(ValueError, "Expected 22 counties"):
                builder.build_admin_areas(town_dir, village_dir)

            with self.assertRaisesRegex(ValueError, "unknown town"):
                builder.build_admin_areas(
                    town_dir, village_dir, expected_county_count=None
                )

    def test_check_mode_writes_nothing_and_overwrite_guard_works(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            output_dir = root / "out"
            town_dir.mkdir()
            village_dir.mkdir()

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                        },
                        [_box_ring(121.52, 25.01, 121.56, 25.05)],
                    ),
                ],
            )
            _write_village_shapefile(
                village_dir / "VILLAGE_NLSC_1151126.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "VILLCODE": "63000030001",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                            "VILLNAME": "錦安里",
                        },
                        [_box_ring(121.525, 25.025, 121.535, 25.035)],
                    ),
                ],
            )

            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                builder.build(
                    town_dir,
                    village_dir,
                    output_dir,
                    check_only=True,
                    overwrite=False,
                    expected_county_count=None,
                )

            target = output_dir / builder.OUTPUT_FILENAME
            self.assertFalse(target.exists())
            self.assertFalse(output_dir.exists())
            self.assertIn("2 rows", stdout.getvalue())

            with contextlib.redirect_stdout(io.StringIO()):
                builder.build(
                    town_dir,
                    village_dir,
                    output_dir,
                    check_only=False,
                    overwrite=False,
                    expected_county_count=None,
                )
            self.assertTrue(target.is_file())
            parsed = json.loads(target.read_text(encoding="utf-8"))
            self.assertEqual(len(parsed), 2)

            with self.assertRaises(FileExistsError):
                builder.build(
                    town_dir,
                    village_dir,
                    output_dir,
                    check_only=False,
                    overwrite=False,
                    expected_county_count=None,
                )

            with contextlib.redirect_stdout(io.StringIO()):
                builder.build(
                    town_dir,
                    village_dir,
                    output_dir,
                    check_only=False,
                    overwrite=True,
                    expected_county_count=None,
                )

    def test_fails_clearly_when_main_shapefile_missing_or_ambiguous(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            town_dir.mkdir()
            village_dir.mkdir()

            with self.assertRaisesRegex(FileNotFoundError, "No Town main shapefile"):
                builder.build_admin_areas(
                    town_dir, village_dir, expected_county_count=None
                )

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                        },
                        [_box_ring(121.52, 25.01, 121.56, 25.05)],
                    )
                ],
            )
            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140319.shp",
                [
                    (
                        {
                            "COUNTYCODE": "63000",
                            "TOWNCODE": "63000030",
                            "COUNTYNAME": "臺北市",
                            "TOWNNAME": "大安區",
                        },
                        [_box_ring(121.52, 25.01, 121.56, 25.05)],
                    )
                ],
            )

            with self.assertRaisesRegex(ValueError, "Ambiguous Town main shapefiles"):
                builder.build_admin_areas(
                    town_dir, village_dir, expected_county_count=None
                )

    def test_rejects_out_of_range_representative_point_and_repairs_invalid_polygon(self):
        # Self-intersecting bowtie polygon in Taipei should be repaired cleanly.
        bowtie = Polygon(
            [
                (121.50, 25.00),
                (121.52, 25.02),
                (121.52, 25.00),
                (121.50, 25.02),
                (121.50, 25.00),
            ]
        )
        self.assertFalse(bowtie.is_valid)
        repaired_area = builder._GroupedArea(
            county_code="63000",
            town_code="63000030",
            village_code="",
            county_name="臺北市",
            town_name="大安區",
            village_name=None,
            geometries=[bowtie],
        )
        row = builder._geometry_to_row(repaired_area)
        self.assertTrue(25.0 <= row[3] <= 25.02)
        self.assertTrue(121.50 <= row[4] <= 121.52)

        # Out-of-range coordinates (outside Taiwan lat 21–27 / lon 118–123) must fail.
        far_away = builder._GroupedArea(
            county_code="63000",
            town_code="63000030",
            village_code="",
            county_name="臺北市",
            town_name="越界區",
            village_name=None,
            geometries=[Polygon(_box_ring(139.70, 35.65, 139.80, 35.75))],
        )
        with self.assertRaisesRegex(ValueError, "out of Taiwan range"):
            builder._geometry_to_row(far_away)

    def test_merges_village_supplement_when_villcode_exists_in_main(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            town_dir = root / "towns"
            village_dir = root / "villages"
            town_dir.mkdir()
            village_dir.mkdir()

            _write_town_shapefile(
                town_dir / "TOWN_MOI_1140318.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                        },
                        [_box_ring(120.58, 22.62, 120.75, 22.72)],
                    )
                ],
            )
            _write_village_shapefile(
                village_dir / "VILLAGE_NLSC_1151126.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "VILLCODE": "10013280006",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                            "VILLNAME": "三和村",
                        },
                        [_box_ring(120.60, 22.70, 120.61, 22.71)],
                    )
                ],
            )
            _write_village_shapefile(
                village_dir / "Village_Sanhe.shp",
                [
                    (
                        {
                            "COUNTYCODE": "10013",
                            "TOWNCODE": "10013280",
                            "VILLCODE": "10013280006",
                            "COUNTYNAME": "屏東縣",
                            "TOWNNAME": "瑪家鄉",
                            "VILLNAME": "三和村",
                        },
                        [_box_ring(120.588, 22.705, 120.595, 22.717)],
                    )
                ],
            )

            rows, stats = builder.build_admin_areas(
                town_dir, village_dir, expected_county_count=None
            )
            self.assertEqual(stats.villages, 1)
            self.assertEqual(stats.merged_village_supplements, 1)
            self.assertEqual(stats.added_village_supplements, 0)
            self.assertEqual(rows[1][5:], [22.7, 120.588, 22.717, 120.61])


if __name__ == "__main__":
    unittest.main()
