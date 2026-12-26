import contextlib
import importlib.util
import io
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("cloudkit_schema", ROOT / "scripts" / "cloudkit_schema.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

DEPLOYED = """DEFINE SCHEMA

RECORD TYPE Trip (
    "___recordID" REFERENCE QUERYABLE,
    "name" STRING,
    "updatedAt" TIMESTAMP,
    "roles" LIST<INT64>,
    GRANT READ TO "_world"
);
"""


class CloudKitSchemaTests(unittest.TestCase):
    def test_the_schema_matches_the_sync_layer_and_keeps_what_is_deployed(self):
        """A failure means SyncSchema.swift changed: regenerate the schema and
        deploy it to Production before shipping (see the script), or put back
        what Production already has."""
        self.assertEqual(MODULE.main([]), 0)

    def test_every_field_kind_has_a_cloudkit_type(self):
        swift = MODULE.SWIFT.read_text()
        kinds = set(MODULE.re.findall(r'SyncFieldSpec\("\w+", \.(\w+)', swift))
        self.assertTrue(kinds)
        self.assertLessEqual(kinds, set(MODULE.KINDS))

    def test_every_library_record_carries_its_id_and_format_and_the_device_list_does_not(self):
        types = MODULE.parse(MODULE.CKDB.read_text())
        self.assertIn("SyncDevice", types)
        self.assertEqual(set(types["SyncDevice"]) - {f for f in types["SyncDevice"] if f.startswith("___")},
                         {"platform", "appVersion", "reads", "writes", "lastSeenAt"})
        for name, fields in types.items():
            if name in ("Users", "SyncDevice"):
                continue
            if name.startswith("Own"):
                self.assertEqual(fields.get("mid"), "ENCRYPTED STRING", name)
                self.assertEqual(fields.get("fmt"), "ENCRYPTED INT64", name)
            else:
                self.assertEqual(fields.get("mid"), "STRING", name)
                self.assertEqual(fields.get("fmt"), "INT64", name)

    def test_own_zone_types_encrypt_every_non_asset_field(self):
        types = MODULE.parse(MODULE.CKDB.read_text())
        own_types = {name: fields for name, fields in types.items() if name.startswith("Own")}
        self.assertEqual(len(own_types), 25, "one encrypted Own* type per current SyncRecordType")
        self.assertEqual(own_types["OwnPreviewAsset"]["preview"], "ASSET")
        self.assertEqual(own_types["OwnPerson"]["avatar"], "ASSET")
        self.assertEqual(own_types["OwnVoiceMemory"]["audio"], "ASSET")
        asset_fields = {("OwnPreviewAsset", "preview"), ("OwnPerson", "avatar"), ("OwnVoiceMemory", "audio")}
        for name, fields in own_types.items():
            for field, kind in fields.items():
                if field.startswith("___"):
                    continue
                if (name, field) in asset_fields:
                    self.assertEqual(kind, "ASSET")
                else:
                    self.assertTrue(kind.startswith("ENCRYPTED "), f"{name}.{field} was {kind}")

    def test_whom_words_rest_on_is_in_the_own_zone_alone(self):
        types = MODULE.record_types(MODULE.SWIFT.read_text(), rests_on=True)
        having = {name for name, fields in types.items() if "restsOn" in dict(fields)}
        self.assertEqual(having, {"Own" + name for name in (
            "Memory", "MemoryRevision", "MediaTag", "Favorite", "PlaceOverride", "UserGroupItem", "PhotoNote", "PlaceNote",
            "CollectionMemory", "Comment", "MemoryStamp", "TimeCapsule", "VoiceMemory")})
        self.assertTrue(all(dict(types[name])["restsOn"] == "ENCRYPTED STRING" for name in having))

    def test_own_only_record_type_never_emits_plaintext_shared_type(self):
        real_types = MODULE.parse(MODULE.CKDB.read_text())
        for own_only in ("Person", "PeopleGroup", "KnownPlaceBook", "FaceObservation"):
            self.assertNotIn(own_only, real_types, f"{own_only} must never emit a plaintext shared table")
            self.assertIn("Own" + own_only, real_types, f"Own{own_only} must be emitted for the own zone")

        swift = MODULE.SWIFT.read_text().replace(
            '    case faceObservation = "FaceObservation"\n',
            '    case faceObservation = "FaceObservation"\n    case privateNote = "PrivateNote"\n',
            1,
        ).replace(
            '        // Own-zone only: face metadata',
            '        .privateNote: SyncTypeSpec(\n'
            '            fields: [\n'
            '                SyncFieldSpec("title", .string),\n'
            '                SyncFieldSpec("attachment", .asset),\n'
            '                SyncFieldSpec("updatedAt", .date, .stamp)\n'
            '            ],\n'
            '            ownership: .authored(field: "ownerAccountID"), stampField: "updatedAt", editorField: nil\n'
            '        ),\n'
            '        // Own-zone only: face metadata',
            1,
        )
        scope = MODULE.OWN_SCOPE.read_text().replace(
            '        case .previewAsset:\n',
            '        case .privateNote:\n            return [.own]\n        case .previewAsset:\n',
            1,
        )
        types = MODULE.record_types(swift, scope_swift=scope)
        self.assertNotIn("PrivateNote", types, "own-only types must never emit a plaintext shared table")
        self.assertIn("OwnPrivateNote", types)
        self.assertEqual(dict(types["OwnPrivateNote"]), {
            "title": "ENCRYPTED STRING",
            "attachment": "ASSET",
            "updatedAt": "ENCRYPTED TIMESTAMP",
            "mid": "ENCRYPTED STRING",
            "fmt": "ENCRYPTED INT64",
        })

    def test_parse_reads_encrypted_fields_and_lost_catches_encryption_change(self):
        encrypted = """DEFINE SCHEMA

RECORD TYPE OwnTrip (
    "___recordID" REFERENCE QUERYABLE,
    "name" ENCRYPTED STRING,
    "updatedAt" ENCRYPTED TIMESTAMP,
    "mid" ENCRYPTED STRING,
    "fmt" ENCRYPTED INT64,
    GRANT READ TO "_world"
);
"""
        parsed = MODULE.parse(encrypted)
        self.assertEqual(parsed, {
            "OwnTrip": {
                "___recordID": "REFERENCE",
                "name": "ENCRYPTED STRING",
                "updatedAt": "ENCRYPTED TIMESTAMP",
                "mid": "ENCRYPTED STRING",
                "fmt": "ENCRYPTED INT64",
            }
        })
        plain = MODULE.parse(encrypted.replace('"name" ENCRYPTED STRING', '"name" STRING'))
        self.assertEqual(
            MODULE.lost(parsed, plain),
            ["OwnTrip.name is deployed as ENCRYPTED STRING but the schema now says STRING"],
        )

    def test_the_deployed_file_is_a_real_schema(self):
        deployed = MODULE.parse(MODULE.DEPLOYED.read_text())
        self.assertGreaterEqual(len(deployed), 17, "Users plus the 16 library types deployed on 2026-11-29")
        self.assertEqual(deployed["Trip"]["name"], "STRING")

    def test_parse_reads_types_fields_and_lists_but_not_indexes_or_grants(self):
        self.assertEqual(MODULE.parse(DEPLOYED), {
            "Trip": {"___recordID": "REFERENCE", "name": "STRING", "updatedAt": "TIMESTAMP", "roles": "LIST<INT64>"}
        })

    def test_adding_is_fine_but_waits_for_a_deploy(self):
        deployed = MODULE.parse(DEPLOYED)
        needed = MODULE.parse(DEPLOYED.replace('"name" STRING,', '"name" STRING,\n    "fmt" INT64,')
                              + 'RECORD TYPE SyncDevice (\n    "reads" INT64\n);\n')
        self.assertEqual(MODULE.lost(deployed, needed), [])
        self.assertEqual(MODULE.pending(deployed, needed), ["Trip.fmt INT64", "record type SyncDevice"])
        self.assertEqual(MODULE.pending(deployed, deployed), [])

    def test_removing_or_retyping_what_is_deployed_fails(self):
        deployed = MODULE.parse(DEPLOYED)
        removed_field = MODULE.parse(DEPLOYED.replace('    "name" STRING,\n', ''))
        self.assertEqual(MODULE.lost(deployed, removed_field), ["Trip.name is deployed but no longer in the schema"])
        retyped = MODULE.parse(DEPLOYED.replace('"updatedAt" TIMESTAMP', '"updatedAt" STRING'))
        self.assertEqual(MODULE.lost(deployed, retyped),
                         ["Trip.updatedAt is deployed as TIMESTAMP but the schema now says STRING"])
        self.assertEqual(MODULE.lost(deployed, {}), ["record type Trip is deployed but no longer in the schema"])

    def test_the_deployed_file_only_grows_against_the_base(self):
        current = MODULE.DEPLOYED.read_text()
        original = MODULE.deployed_at
        try:
            for at_base, expected in [(current, 0), (None, 0),
                                      (current.replace('"name" STRING,', '"name" STRING,\n    "gone" STRING,', 1), 1)]:
                MODULE.deployed_at = lambda ref, text=at_base: text
                with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(MODULE.main(["--base", "origin/main"]), expected, repr(at_base)[:40])
        finally:
            MODULE.deployed_at = original

    def test_the_base_revision_is_read_from_git(self):
        self.assertEqual(MODULE.deployed_at("HEAD"), MODULE.DEPLOYED.read_text())
        with self.assertRaises(MODULE.UnknownRevision):
            MODULE.deployed_at("0000000000000000000000000000000000000000")
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(MODULE.main(["--base", "origin/no-such-branch"]), 1)
            self.assertEqual(MODULE.main(["--base"]), 1)

    def test_a_schema_source_this_script_cannot_read_is_reported(self):
        swift = MODULE.SWIFT.read_text()
        with self.assertRaises(MODULE.SchemaSourceChanged):
            MODULE.record_types(swift.replace("static let deviceFields", "static let deviceEntries"))

    def test_the_release_check_fails_while_something_waits_for_a_deploy(self):
        waiting = MODULE.pending(MODULE.parse(MODULE.DEPLOYED.read_text()), MODULE.parse(MODULE.CKDB.read_text()))
        self.assertEqual(MODULE.main(["--release"]), 1 if waiting else 0)

    def test_circle_types_emit_plaintext_without_own_copies(self):
        types = MODULE.parse(MODULE.CKDB.read_text())
        expected_circle_types = ("CircleMeta", "DailyMoment", "DailyReply", "DailyReaction")
        for name in expected_circle_types:
            self.assertIn(name, types, f"{name} must be emitted into CloudKitSchema.ckdb")
            self.assertNotIn("Own" + name, types, f"{name} must never emit an encrypted Own* copy")
            for field, kind in types[name].items():
                self.assertFalse(
                    kind.startswith("ENCRYPTED "),
                    f"CKShare circle type {name}.{field} must never be ENCRYPTED (got {kind})",
                )
        for forbidden in ("latitude", "longitude", "personID", "embedding", "cropData"):
            self.assertNotIn(forbidden, types["DailyMoment"])
        # Confirm CircleMeta is emitted even though its only space is `.circle`.
        self.assertEqual(types["CircleMeta"]["ownerAccountID"], "STRING")
        self.assertEqual(types["DailyReaction"]["isLiked"], "INT64")


if __name__ == "__main__":
    unittest.main()
