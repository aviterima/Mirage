"""Owner-run setup. Uses gcloud and optionally an already authenticated GitHub CLI.
Creates only an Android-restricted key. Never edits old keys, services or quotas.
Pass the existing project ID explicitly. No secret appears in arguments or output.
"""
import json
import os
import re
import shutil
import subprocess
import sys

KEY_ID = "mirage-play-android"
LABEL = "Mirage Play Android"
PACKAGE = "com.erikaai.mirage"
SIGNER = "590AC382A1B197C969B17A1120B053CD86E18BD5"
SERVICES = {"maps-android-backend.googleapis.com", "directions-backend.googleapis.com",
            "geocoding-backend.googleapis.com", "places.googleapis.com"}
REPO = "github.com/aviterima/Mirage"
SECRET = "MIRAGE_PLAY_MAPS_API_KEY"


class Stop(Exception):
    pass


def command(argv, stage, body=b""):
    env = dict(os.environ, CLOUDSDK_CORE_DISABLE_FILE_LOGGING="true",
               CLOUDSDK_CORE_LOG_HTTP="false", CLOUDSDK_CORE_DISABLE_PROMPTS="true",
               GH_HOST="github.com", GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1")
    env.pop("GH_DEBUG", None)
    try:
        result = subprocess.run(argv, env=env, input=body, capture_output=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        raise Stop(stage + " did not finish. Check permissions and key status before retrying.") from None
    if result.returncode:
        raise Stop(stage + " failed. Review your sign-in and permissions.")
    return result.stdout.strip()


def verify(meta):
    rules = meta.get("restrictions", {})
    apps = rules.get("androidKeyRestrictions", {}).get("allowedApplications", [])
    targets = rules.get("apiTargets", [])
    return (meta.get("displayName") == LABEL and meta.get("name", "").endswith("/keys/" + KEY_ID)
            and not meta.get("deleteTime") and not meta.get("serviceAccountEmail")
            and set(rules) == {"androidKeyRestrictions", "apiTargets"}
            and len(apps) == 1 and apps[0].get("packageName") == PACKAGE
            and apps[0].get("sha1Fingerprint", "").upper().replace(":", "") == SIGNER
            and len(targets) == len(SERVICES) and {t["service"] for t in targets} == SERVICES
            and not any(t.get("methods") for t in targets))


def run(project, sync):
    if not re.fullmatch(r"[a-z][a-z0-9-]{4,28}[a-z0-9]", project):
        raise Stop("Supply the existing project ID.")
    def cloud(stage, *args):
        return command(["gcloud", "services", *args, "--project=" + project,
                        "--verbosity=error"], stage)

    def secret_names():
        output = command(["gh", "secret", "list", "--app", "actions", "--repo", REPO],
                         "GitHub secret list")
        return {line.split()[0].upper() for line in output.decode().splitlines() if line.strip()}

    print("Project", project, "•", LABEL, "•", PACKAGE)
    if sync:
        if not shutil.which("gh"):
            raise Stop("GitHub CLI is unavailable. Use --cloud-only for private manual transfer.")
        if SECRET in secret_names():
            raise Stop("GitHub already lists the dedicated secret. It was left unchanged.")
    enabled = set(cloud("Service check", "list", "--enabled",
                        "--format=value(config.name)").decode().splitlines())
    missing = (SERVICES | {"apikeys.googleapis.com"}) - enabled
    if missing:
        raise Stop("Setup paused. No services were enabled. Missing " + ", ".join(sorted(missing)))
    keys = json.loads(cloud("Key list", "api-keys", "list", "--format=json(name,displayName)"))
    if not isinstance(keys, list):
        raise Stop("Could not check for existing credentials.")
    matches = [k for k in keys if k["name"].endswith("/keys/" + KEY_ID) or k.get("displayName") == LABEL]
    if matches:
        if len(matches) != 1 or not matches[0]["name"].endswith("/keys/" + KEY_ID):
            raise Stop("A similarly named key exists. No credentials changed.")
    else:
        cloud("Restricted key creation", "api-keys", "create", "--key-id=" + KEY_ID,
              "--display-name=" + LABEL,
              f"--allowed-application=sha1_fingerprint={SIGNER},package_name={PACKAGE}",
              *["--api-target=service=" + name for name in sorted(SERVICES)], "--format=none")
    info = json.loads(cloud("Restriction check", "api-keys", "describe", KEY_ID, "--format=json"))
    if not verify(info):
        raise Stop("The restrictions could not be verified. No key sent to GitHub.")
    print("Verified the Play signing certificate, package and four API restrictions.")
    if not sync:
        print("Google Cloud setup complete. Open the first link below and copy the new key named", LABEL)
        print("Use the second link to save it privately as the GitHub Actions secret", SECRET)
        print("Keep the key out of chat, code and screenshots.")
        print("https://console.cloud.google.com/apis/credentials?project=" + project)
        print("https://github.com/aviterima/Mirage/settings/secrets/actions/new")
        return
    if SECRET in secret_names():
        raise Stop("The secret was added during setup. No replacement attempted.")
    key = cloud("New key read", "api-keys", "get-key-string", KEY_ID, "--format=value(keyString)")
    if not re.fullmatch(rb"AIza[0-9A-Za-z_-]{35}", key):
        raise Stop("Unexpected key format. GitHub was left unchanged.")
    command(["gh", "secret", "set", SECRET, "--app", "actions", "--repo", REPO],
            "GitHub secret write", key)
    if SECRET not in secret_names():
        raise Stop("Could not confirm the new GitHub secret. Verify it before continuing.")
    print("Google Cloud setup complete. GitHub confirms", SECRET, "in", REPO)


def main(args):
    if len(args) != 2 or args[1] not in ("--cloud-only", "--with-github", "--setup"):
        raise Stop("Run with PROJECT_ID and --cloud-only, --with-github or --setup.")
    sync = args[1] == "--with-github"
    if args[1] == "--setup":
        if shutil.which("gh"):
            try:
                command(["gh", "auth", "status", "--hostname", "github.com"], "GitHub CLI access")
                sync = True
            except Stop:
                pass
        if not sync:
            print("No signed-in GitHub CLI found. Use the private GitHub form after setup.")
    run(args[0], sync)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Stop as e:
        sys.exit(str(e))
    except Exception:
        sys.exit("Unexpected response. Check key status privately before proceeding.")
