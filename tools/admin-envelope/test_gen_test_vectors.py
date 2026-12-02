"""驗證 test_vectors.json 與 gen_test_vectors.py 一致，並以私鑰自我測試每一組正例與反例。"""

import json
import unittest

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

import envelope_format as ef
import gen_test_vectors


class TestVectorsSelfTest(unittest.TestCase):
    def setUp(self):
        self.data = json.loads(gen_test_vectors.VECTORS_PATH.read_text(encoding="utf-8"))
        self.private_keys = {
            entry["keyId"]: X25519PrivateKey.from_private_bytes(bytes.fromhex(entry["privateHex"]))
            for entry in self.data["keys"].values()
        }

    def test_committed_json_matches_generator_output_byte_for_byte(self):
        committed = gen_test_vectors.VECTORS_PATH.read_text(encoding="utf-8")
        self.assertEqual(gen_test_vectors.render_vectors_json(), committed)

    def test_every_positive_vector_decrypts_back_to_expected_fields(self):
        self.assertGreaterEqual(len(self.data["vectors"]), 8)
        for vec in self.data["vectors"]:
            with self.subTest(vector=vec["id"]):
                handle = bytes.fromhex(vec["reporterHandleHex"])
                envelope = bytes.fromhex(vec["envelopeHex"])
                expected_pt = bytes.fromhex(vec["plaintextHex"])
                self.assertEqual(ef.ENVELOPE_SIZE, len(envelope))
                self.assertEqual(ef.PLAINTEXT_SIZE, len(expected_pt))

                key_id, plaintext, decoded = ef.open_envelope(
                    envelope,
                    reporter_handle=handle,
                    private_keys=self.private_keys,
                )
                self.assertEqual(vec["keyId"], key_id)
                self.assertEqual(expected_pt, plaintext)

                exp = vec["expectedDecoded"]
                self.assertEqual(exp["formatVersion"], decoded.format_version)
                self.assertEqual(exp["presence"], decoded.presence)
                self.assertEqual(exp["hasAccount"], decoded.has_account)
                self.assertEqual(exp["hasSurvey"], decoded.has_survey)
                self.assertEqual(exp["truncated"], decoded.truncated)
                self.assertEqual(exp["uid"], decoded.fields.uid)
                self.assertEqual(exp["name"], decoded.fields.name)
                self.assertEqual(exp["area"], decoded.fields.area)
                self.assertEqual(exp["phone"], decoded.fields.phone)
                self.assertEqual(exp["bloodType"], decoded.fields.blood_type)
                self.assertEqual(exp["medicalInfo"], decoded.fields.medical_info)
                self.assertEqual(exp["emergencyContactName"], decoded.fields.emergency_contact_name)
                self.assertEqual(exp["emergencyContactPhone"], decoded.fields.emergency_contact_phone)
                self.assertEqual(exp["emergencyContactRelation"], decoded.fields.emergency_contact_relation)

                if exp["survey"] is None:
                    self.assertIsNone(decoded.fields.survey)
                else:
                    self.assertIsNotNone(decoded.fields.survey)
                    s = decoded.fields.survey
                    es = exp["survey"]
                    self.assertEqual(tuple(es["injuries"]), s.injuries)
                    self.assertEqual(es["mobility"], s.mobility)
                    self.assertEqual(es["location"], s.location)
                    self.assertEqual(es["companions"], s.companions)
                    self.assertEqual(es["housing"], s.housing)
                    self.assertEqual(tuple(es["needs"]), s.needs)
                    self.assertEqual(tuple(es["vulnerable"]), s.vulnerable)
                    self.assertEqual(tuple(es["selfVulnerable"]), s.self_vulnerable)
                    self.assertEqual(es["notes"], s.notes)

    def test_every_negative_vector_fails_to_open(self):
        ids = {vec["id"] for vec in self.data["negativeVectors"]}
        self.assertTrue({"N1_key_id_zero", "N2_tampered_ciphertext", "N5_wrong_handle"}.issubset(ids))
        for vec in self.data["negativeVectors"]:
            with self.subTest(vector=vec["id"]):
                handle = bytes.fromhex(vec["reporterHandleHex"])
                envelope = bytes.fromhex(vec["envelopeHex"])
                with self.assertRaises(ef.EnvelopeError):
                    ef.open_envelope(envelope, reporter_handle=handle, private_keys=self.private_keys)


if __name__ == "__main__":
    unittest.main()
