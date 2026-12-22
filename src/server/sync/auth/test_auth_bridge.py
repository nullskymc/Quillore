import json
import unittest
from unittest.mock import patch

import auth_bridge


class AuthBridgeClientIdTests(unittest.TestCase):
    def test_load_config_requires_allowed_google_client_ids(self) -> None:
        with self.assertRaises(SystemExit) as ctx:
            auth_bridge.load_config({"PGRST_JWT_SECRET": "secret"})
        self.assertIn("ALLOWED_GOOGLE_CLIENT_IDS", str(ctx.exception))

        with self.assertRaises(SystemExit) as ctx:
            auth_bridge.load_config({
                "PGRST_JWT_SECRET": "secret",
                "ALLOWED_GOOGLE_CLIENT_IDS": " ,  , ",
            })
        self.assertIn("ALLOWED_GOOGLE_CLIENT_IDS", str(ctx.exception))

    def test_load_config_parses_comma_separated_client_ids(self) -> None:
        secret, allowed, *_ = auth_bridge.load_config({
            "PGRST_JWT_SECRET": "secret",
            "ALLOWED_GOOGLE_CLIENT_IDS": "client-a.apps.googleusercontent.com, client-b.apps.googleusercontent.com ",
        })
        self.assertEqual(secret, "secret")
        self.assertEqual(
            allowed,
            {
                "client-a.apps.googleusercontent.com",
                "client-b.apps.googleusercontent.com",
            },
        )

    def test_verify_rejects_empty_allowed_client_ids_without_calling_upstream(self) -> None:
        with patch.object(auth_bridge, "fetch_json") as mock_fetch:
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids=set(),
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "allowed_client_ids_not_configured")
        mock_fetch.assert_not_called()

    def test_verify_rejects_foreign_client_id(self) -> None:
        with patch.object(
            auth_bridge,
            "fetch_json",
            return_value=(
                200,
                {
                    "expires_in": "3500",
                    "scope": auth_bridge.DRIVE_FILE_SCOPE,
                    "aud": "foreign-app.apps.googleusercontent.com",
                },
            ),
        ) as mock_fetch:
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "client_id_not_allowed")
        self.assertEqual(mock_fetch.call_count, 1)

    def test_verify_rejects_mismatched_azp_even_when_aud_matches(self) -> None:
        with patch.object(
            auth_bridge,
            "fetch_json",
            return_value=(
                200,
                {
                    "expires_in": "3500",
                    "scope": auth_bridge.DRIVE_FILE_SCOPE,
                    "aud": "quillore.apps.googleusercontent.com",
                    "azp": "foreign-app.apps.googleusercontent.com",
                },
            ),
        ):
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(identity)
        self.assertEqual(err, "client_id_not_allowed")

    def test_verify_accepts_allowed_client_id(self) -> None:
        responses = [
            (
                200,
                {
                    "expires_in": "3500",
                    "scope": f"openid {auth_bridge.DRIVE_FILE_SCOPE}",
                    "aud": "quillore.apps.googleusercontent.com",
                    "azp": "quillore.apps.googleusercontent.com",
                },
            ),
            (
                200,
                {
                    "user": {
                        "permissionId": "perm_12345678",
                        "emailAddress": "alice@example.com",
                        "displayName": "Alice",
                    }
                },
            ),
        ]
        with patch.object(auth_bridge, "fetch_json", side_effect=responses):
            identity, err = auth_bridge.verify_google_access_token(
                access_token="x" * 32,
                allowed_client_ids={"quillore.apps.googleusercontent.com"},
                tokeninfo_url="https://tokeninfo.example",
                drive_about_url="https://drive.example",
            )
        self.assertIsNone(err)
        self.assertEqual(
            identity,
            {
                "userId": "google:perm_12345678",
                "email": "alice@example.com",
                "displayName": "Alice",
            },
        )


if __name__ == "__main__":
    unittest.main()
