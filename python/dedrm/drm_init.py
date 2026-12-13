"""Just-in-time DRM key extraction for one Kindle KFX book.

The extractor reads the device identity, exercises the Kindle DRM SDK for one
voucher, validates the derived page key against that book, and updates the
local ``drm_keys.json`` cache.
"""

import contextlib
import json
import os
import re
import subprocess
import sys
import time

from io import BytesIO

from dedrm import drmion, native_extractor, voucher_v4

# Shared metadata key prefix — keys starting with this are the shared
# device metadata key, not per-book voucher keys.
_SHARED_METADATA_KEY_PREFIX = "6533356635"

# Pattern for captured keys from crypto_hook.so
_AES_KEY_RE = re.compile(r"^EVP_256_KEY:([0-9a-f]+)\s+IV:([0-9a-f]+)")

_ACSR_PATH = "/var/local/java/prefs/acsr"
_KEY_LOG_PATH = "/mnt/us/crypto_keys.log"
_JAVA_LAUNCHERS = ("/usr/java/bin/cvm", "/usr/java/bin/java")
_CVM_DLOPEN_GLOBAL = "/usr/java/lib/arm/libdlopen_global.so"


class JavaRuntimeUnavailable(RuntimeError):
    """No supported Kindle Java launcher is installed."""


def _find_java_launcher():
    """Return the Kindle JVM launcher, preserving the proven cvm path first."""
    for launcher in _JAVA_LAUNCHERS:
        if os.path.isfile(launcher):
            return launcher
    raise JavaRuntimeUnavailable(
        "no supported Kindle Java launcher found (tried "
        + ", ".join(_JAVA_LAUNCHERS)
        + ")"
    )


@contextlib.contextmanager
def _temporary_key_log():
    """Remove captured key material whenever an extraction attempt finishes."""
    try:
        yield _KEY_LOG_PATH
    finally:
        try:
            os.remove(_KEY_LOG_PATH)
        except OSError:
            pass


def _read_account_secrets():
    """Read account secrets from ACSR, split into individual secrets.

    Newer Kindle firmware can store several comma-separated account secrets
    in one file, while the SDK accepts a single ACCOUNT_SECRET lock parameter
    per JVM run. Callers iterate the returned list with one JVM run each.
    Returns an empty list when the file is missing or empty; older firmware
    legitimately has no ACSR and derives keys from the device serial alone.
    """
    try:
        with open(_ACSR_PATH, "rb") as acsr_file:
            raw = acsr_file.read()
    except OSError:
        return []
    secrets = [
        part.strip()
        for part in raw.decode("utf-8", errors="replace").split(",")
    ]
    return [secret for secret in secrets if secret]


def _preflight_check(secrets):
    """Warn when the account secret is unavailable, but allow extraction.

    Older Kindle firmware derives book access from the device serial alone and
    legitimately has no ACSR file. Newer firmware supplies ACSR as an additional
    lock parameter, so a populated file remains supported without a warning.
    """
    if secrets:
        return

    print(
        "DRM key extraction: WARNING: Account secret is missing or empty; "
        "continuing with device serial only (expected on older Kindle firmware).",
        file=sys.stderr,
        flush=True,
    )


def _find_voucher_for_kfx(kfx_path):
    """Find the voucher file for a specific KFX file.

    Looks for *.sdr/assets/voucher next to the KFX file.
    Returns the voucher path or None.
    """
    base = os.path.splitext(kfx_path)[0]
    sdr_dir = base + ".sdr"
    voucher_path = os.path.join(sdr_dir, "assets", "voucher")
    if os.path.isfile(voucher_path):
        return voucher_path
    return None


def _parse_voucher_envelope(voucher_data):
    """Read a voucher envelope's version, lock parameters and voucher id.

    Returns None when the data does not look like a VoucherEnvelope, so callers
    can fall back to the SDK path rather than fail on an unexpected shape.
    """
    from dedrm.ion import BinaryIonParser, addprottable

    def opener(data):
        parser = BinaryIonParser(BytesIO(data))
        addprottable(parser)
        parser.reset()
        return parser

    envelope = opener(voucher_data)
    if not envelope.hasnext():
        return None
    type_name = envelope.gettypename()
    prefix = "com.amazon.drm.VoucherEnvelope@"
    if not isinstance(type_name, str) or not type_name.startswith(prefix):
        return None
    try:
        version = int(type_name[len(prefix):].split(".")[0])
    except ValueError:
        return None

    info = {"version": version, "lock_parameters": [], "voucher_id": ""}
    envelope.next()
    envelope.stepin()
    while envelope.hasnext():
        envelope.next()
        field = envelope.getfieldname()
        if field == "voucher":
            info["voucher_id"] = _parse_voucher_id(envelope.lobvalue())
        elif field == "strategy":
            if envelope.gettypename() != "com.amazon.drm.PIDv3@1.0":
                continue
            envelope.stepin()
            while envelope.hasnext():
                envelope.next()
                if envelope.getfieldname() != "lock_parameters":
                    continue
                envelope.stepin()
                while envelope.hasnext():
                    envelope.next()
                    info["lock_parameters"].append(envelope.stringvalue())
                envelope.stepout()
            envelope.stepout()
    envelope.stepout()
    return info


def _parse_voucher_id(inner_voucher_data):
    """Return the inner Voucher's id, or an empty string when it has none."""
    from dedrm.ion import BinaryIonParser, addprottable

    inner = BinaryIonParser(BytesIO(inner_voucher_data))
    addprottable(inner)
    inner.reset()
    if not inner.hasnext():
        return ""
    inner.next()
    if inner.gettypename() != "com.amazon.drm.Voucher@1.0":
        return ""
    voucher_id = ""
    inner.stepin()
    while inner.hasnext():
        inner.next()
        if inner.getfieldname() == "id":
            voucher_id = inner.stringvalue()
    inner.stepout()
    return voucher_id


def _try_account_secret_derivation(kfx_path, voucher_path, serial, secrets):
    """Derive a book's page key from the account secret, without the SDK.

    VoucherEnvelope versions from 10001 on key their ciphertext on the
    ACCOUNT_SECRET lock parameter rather than on the device serial alone. The
    Kindle SDK on firmware 5.20.x refuses to attach those vouchers
    (``YJReaderSDKException: Failed to attach voucher [ErrorCode:48]``), so the
    same derivation the SDK performs is done here in Python.

    Returns ``(page_key, voucher_key)`` once a candidate decrypts the voucher
    and is accepted by every DRMION blob of the book, or None when this
    voucher is not one this path can open (older version, unknown lock
    parameter, missing account secret, or no working candidate).
    """
    try:
        with open(voucher_path, "rb") as voucher_file:
            voucher_data = voucher_file.read()
    except OSError:
        return None

    info = None
    try:
        info = _parse_voucher_envelope(voucher_data)
    except Exception:
        info = None
    if not info or info["version"] not in voucher_v4.NEW_KEY_DERIVATION_VERSIONS:
        return None

    lock_parameters = info["lock_parameters"]
    if any(name not in ("ACCOUNT_SECRET", "CLIENT_ID") for name in lock_parameters):
        return None

    candidate_secrets = []
    for value in secrets or []:
        for secret in voucher_v4.unwrap_account_secrets(value):
            if secret not in candidate_secrets:
                candidate_secrets.append(secret)
    if not candidate_secrets:
        candidate_secrets = [b""]

    client_id = serial.encode("ascii", "ignore")
    for secret in candidate_secrets:
        values = {}
        for name in lock_parameters:
            values[name] = secret if name == "ACCOUNT_SECRET" else client_id
        try:
            voucher_keys = voucher_v4.derive_key_candidates(
                values, info["version"], info["voucher_id"]
            )
        except Exception:
            continue
        for voucher_key in voucher_keys:
            try:
                page_key = _extract_page_key_from_data(voucher_data, voucher_key)
            except Exception:
                continue
            valid, _ = _validate_page_key(kfx_path, page_key)
            if valid:
                return page_key, voucher_key
    return None


def _try_legacy_derivation(kfx_path, voucher_path, serial, secrets):
    """Derive a pre-10001 VoucherEnvelope with the bundled ion decoder.

    Versions such as 5 or 11 use the legacy shared-secret scheme (serial and
    optional account secret) and are already implemented by
    ``ion.DrmIonVoucher``. The SDK hook can no longer reach that code on 5.20.x,
    so run it here when the envelope version is outside the 10001+ range.
    """
    try:
        with open(voucher_path, "rb") as voucher_file:
            voucher_data = voucher_file.read()
    except OSError:
        return None

    info = None
    try:
        info = _parse_voucher_envelope(voucher_data)
    except Exception:
        info = None
    if not info or info["version"] in voucher_v4.NEW_KEY_DERIVATION_VERSIONS:
        return None

    from dedrm import ion

    candidate_secrets = []
    for value in secrets or []:
        if isinstance(value, bytes):
            try:
                value = value.decode("ascii")
            except UnicodeDecodeError:
                continue
        if value not in candidate_secrets:
            candidate_secrets.append(value)
        for secret in voucher_v4.unwrap_account_secrets(value):
            if isinstance(secret, bytes):
                try:
                    secret = secret.decode("ascii")
                except UnicodeDecodeError:
                    continue
            if secret not in candidate_secrets:
                candidate_secrets.append(secret)
    if not candidate_secrets:
        candidate_secrets = [""]

    for secret in candidate_secrets:
        try:
            with contextlib.redirect_stdout(sys.stderr):
                voucher = ion.DrmIonVoucher(
                    BytesIO(voucher_data), serial, secret
                )
                voucher.parse()
                voucher.decryptvoucher()
            page_key = voucher.secretkey
        except Exception:
            continue
        if not page_key or len(page_key) != 16:
            continue
        valid, _ = _validate_page_key(kfx_path, page_key)
        if valid:
            return bytes(page_key)
    return None


def _try_stage_derivation(kfx_path, voucher_path, serial, secrets):
    """Derive a page key with the ported KFX stage engines.

    Newer devices receive voucher generations that are not an ION
    ``VoucherEnvelope@...`` document. The stage engines classify the envelope
    by its outer annotation tag and derive the content key from the same
    account secret and client id, covering the generations the 10001+
    derivation cannot parse. Returns the validated 16-byte page key or None.
    """
    try:
        from dedrm import kfx_stages
    except Exception:
        return None

    try:
        with open(voucher_path, "rb") as voucher_file:
            voucher_data = voucher_file.read()
    except OSError:
        return None

    try:
        family = kfx_stages.classify(voucher_data)
    except Exception:
        return None
    if family is None:
        try:
            print(
                "KindlePlugin: voucher not claimed by stage engines:",
                kfx_stages.signatures(voucher_data),
                file=sys.stderr,
            )
        except Exception:
            pass
        return None

    account_secrets = []
    for value in secrets or []:
        for secret in voucher_v4.unwrap_account_secrets(value):
            if isinstance(secret, bytes):
                try:
                    secret = secret.decode("ascii")
                except UnicodeDecodeError:
                    continue
            if secret not in account_secrets:
                account_secrets.append(secret)
    if not account_secrets:
        account_secrets = [""]

    credentials = {"client_id": [serial], "account_secret": account_secrets}
    try:
        page_key = kfx_stages.derive(family, voucher_data, credentials)
    except Exception as error:
        print(
            "KindlePlugin: stage derivation failed:",
            family,
            type(error).__name__,
            error,
            file=sys.stderr,
        )
        return None
    if not page_key or len(page_key) != 16:
        return None

    valid, _ = _validate_page_key(kfx_path, page_key)
    if not valid:
        return None
    return bytes(page_key)


def _cache_page_key(cache_dir, serial, kfx_path, voucher_path, voucher_key, page_key):
    """Record a page key in drm_keys.json and return its book and key ids."""
    book_id = _derive_book_id(voucher_path)
    cache_path = os.path.join(cache_dir, "drm_keys.json")
    cache = _upgrade_key_cache(_load_key_cache(cache_path), serial)
    key_ids = _store_page_key(
        cache,
        book_id,
        voucher_path,
        voucher_key,
        page_key,
        kfx_path,
    )
    os.makedirs(cache_dir, exist_ok=True)
    with open(cache_path, "w") as cache_file:
        json.dump(cache, cache_file, indent=2)
    return book_id, key_ids


def _iter_book_drmion_data(kfx_path):
    """Yield DRMION blobs from a book's main file and sidecar assets."""
    paths = [kfx_path]
    sidecar_root = os.path.splitext(kfx_path)[0] + ".sdr"
    if os.path.isdir(sidecar_root):
        for dirpath, _, filenames in os.walk(sidecar_root):
            for filename in sorted(filenames):
                paths.append(os.path.join(dirpath, filename))

    for path in paths:
        try:
            with open(path, "rb") as source_file:
                data = source_file.read()
        except OSError:
            continue
        if data.startswith(drmion.DRMION_SIGNATURE):
            yield path, data


def _validate_page_key(kfx_path, page_key):
    """Verify a derived page key against all DRMION content for the book."""
    checked = 0
    for path, data in _iter_book_drmion_data(kfx_path):
        checked += 1
        try:
            drmion.decrypt(data, page_key)
        except Exception as error:
            return False, f"page key rejected by {path}: {error}"

    if checked == 0:
        return False, "no DRMION content found for page-key validation"
    return True, None


def _encryption_key_ids_for_book(kfx_path):
    """Collect stable encryption-key identifiers from a book's DRMION data."""
    key_ids = []
    for _, data in _iter_book_drmion_data(kfx_path):
        try:
            data_key_ids = drmion.encryption_key_ids(data)
        except Exception:
            continue
        for key_id in data_key_ids:
            if key_id not in key_ids:
                key_ids.append(key_id)
    return key_ids


def _new_key_cache(serial):
    return {
        "version": 2,
        "device_serial": serial,
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "books": {},
        "keys": {},
    }


def _upgrade_key_cache(cache, serial):
    """Upgrade a legacy cache in place while preserving its book entries."""
    if not isinstance(cache, dict):
        return _new_key_cache(serial)
    cache["version"] = 2
    cache["device_serial"] = serial
    cache.setdefault("generated_at", time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
    cache.setdefault("books", {})
    cache.setdefault("keys", {})
    return cache


def _store_page_key(cache, book_id, voucher_path, voucher_key, page_key, kfx_path):
    """Store a key under both its book entry and stable DRM key identifiers."""
    key_ids = _encryption_key_ids_for_book(kfx_path)
    page_key_hex = page_key.hex()
    cache["books"][book_id] = {
        "source_path": os.path.abspath(kfx_path),
        "voucher_path": voucher_path,
        "voucher_key_256": voucher_key.hex() if voucher_key is not None else "",
        "page_key_128": page_key_hex,
        "encryption_key_ids": key_ids,
    }
    for key_id in key_ids:
        cache["keys"][key_id] = {
            "page_key_128": page_key_hex,
            "book_id": book_id,
        }
    return key_ids


def _select_native_page_key(kfx_path, page_keys):
    """Choose and validate a native page key for one KFX book."""
    key_ids = _encryption_key_ids_for_book(kfx_path)
    candidates = []
    for key_id in key_ids:
        page_key = page_keys.get(key_id)
        if page_key is not None and page_key not in candidates:
            candidates.append(page_key)
    for page_key in page_keys.values():
        if page_key not in candidates:
            candidates.append(page_key)

    errors = []
    for page_key in candidates:
        valid, error = _validate_page_key(kfx_path, page_key)
        if valid:
            return page_key
        errors.append(error)
    detail = "; ".join(error for error in errors if error)
    raise RuntimeError(detail or "native extractor had no key for this book")


def _native_book_fallback(kfx_path, voucher_path, plugin_dir, cache_dir, serial, primary_error):
    """Try an installed native KUAL extractor after primary extraction fails."""
    try:
        page_keys = native_extractor.extract_page_keys(plugin_dir=plugin_dir)
        page_key = _select_native_page_key(kfx_path, page_keys)
        book_id = _derive_book_id(voucher_path)
        cache_path = os.path.join(cache_dir, "drm_keys.json")
        cache = _upgrade_key_cache(_load_key_cache(cache_path), serial)
        key_ids = _store_page_key(
            cache,
            book_id,
            voucher_path,
            None,
            page_key,
            kfx_path,
        )
        os.makedirs(cache_dir, exist_ok=True)
        with open(cache_path, "w") as cache_file:
            json.dump(cache, cache_file, indent=2)
        return {
            "ok": True,
            "book_id": book_id,
            "encryption_key_ids": key_ids,
            "extractor": "native",
        }
    except Exception as native_error:
        detail = f"{primary_error}; native fallback failed: {native_error}"
        java_missing = isinstance(primary_error, JavaRuntimeUnavailable)
        native_missing = isinstance(
            native_error, native_extractor.NativeExtractorUnavailable
        )
        if java_missing and native_missing:
            return {
                "ok": False,
                "code": "drm_extractor_unavailable",
                "message": (
                    "This Kindle firmware does not provide a supported Java DRM runtime, "
                    "and no compatible kfxdedrm native extractor was found."
                ),
                "detail": detail,
            }
        return {
            "ok": False,
            "code": "drm_key_extraction_failed",
            "message": "Book access key extraction failed.",
            "detail": detail,
        }


def extract_book_key(kfx_path, plugin_dir, cache_dir):
    """Extract the decryption key for a single book.

    Derives the voucher key from the account secret in Python when the
    envelope uses the 10001+ scheme, otherwise runs the device SDK with the
    LD_PRELOAD hook, then updates drm_keys.json. Returns a result dict.
    """
    secrets = _read_account_secrets()
    _preflight_check(secrets)

    # Step 1: Find the voucher for this specific book
    voucher_path = _find_voucher_for_kfx(kfx_path)
    if not voucher_path:
        return {"ok": False, "message": "no voucher found for this book"}

    # Step 2: Read device serial
    serial = _read_device_serial()

    # Step 3: Try the pure-Python account-secret derivation first. Vouchers
    # from version 10001 on are keyed on the account secret, and newer firmware
    # keeps its voucher crypto out of the hook's reach, so this path needs no
    # JVM and is the supported one on 5.20.x.
    derived = _try_account_secret_derivation(
        kfx_path, voucher_path, serial, secrets
    )
    if derived:
        page_key, voucher_key = derived
        book_id, key_ids = _cache_page_key(
            cache_dir, serial, kfx_path, voucher_path, voucher_key, page_key
        )
        return {
            "ok": True,
            "book_id": book_id,
            "encryption_key_ids": key_ids,
            "extractor": "account_secret",
        }

    # Step 4: Legacy envelopes (VoucherEnvelope@... below 10001, e.g. version
    # 11 with only CLIENT_ID) use the shared-secret scheme already implemented
    # by ion.DrmIonVoucher. The SDK hook no longer reaches it on 5.20.x.
    legacy_key = _try_legacy_derivation(
        kfx_path, voucher_path, serial, secrets
    )
    if legacy_key:
        book_id, key_ids = _cache_page_key(
            cache_dir, serial, kfx_path, voucher_path, None, legacy_key
        )
        return {
            "ok": True,
            "book_id": book_id,
            "encryption_key_ids": key_ids,
            "extractor": "legacy",
        }

    # Step 5: Newer devices use voucher generations that are not ION
    # VoucherEnvelope documents. The stage engines derive those from their
    # outer tag; they need no JVM either.
    stage_key = _try_stage_derivation(kfx_path, voucher_path, serial, secrets)
    if stage_key:
        book_id, key_ids = _cache_page_key(
            cache_dir, serial, kfx_path, voucher_path, None, stage_key
        )
        return {
            "ok": True,
            "book_id": book_id,
            "encryption_key_ids": key_ids,
            "extractor": "stage_engine",
        }

    with _temporary_key_log() as key_log_path:
        # Step 6: Run the Java extractor with just this voucher. The probe
        # stops the per-secret iteration as soon as one run's captured keys
        # actually decrypt this book's voucher.
        try:
            _extract_keys_with_hook(
                serial,
                [voucher_path],
                plugin_dir,
                secrets,
                probe=lambda: _find_voucher_key(
                    voucher_path, _parse_captured_keys(key_log_path)
                )
                is not None,
            )
        except Exception as error:
            return _native_book_fallback(
                kfx_path, voucher_path, plugin_dir, cache_dir, serial, error
            )

        # Step 7: Parse captured keys
        keys = _parse_captured_keys(key_log_path)
        if not keys:
            return _native_book_fallback(
                kfx_path,
                voucher_path,
                plugin_dir,
                cache_dir,
                serial,
                "no keys captured from device",
            )

        # Step 8: Extract page key
        voucher_key = _find_voucher_key(voucher_path, keys)
        if voucher_key is None:
            return _native_book_fallback(
                kfx_path,
                voucher_path,
                plugin_dir,
                cache_dir,
                serial,
                "could not match key to voucher",
            )

        try:
            page_key = _extract_page_key(voucher_path, voucher_key)
        except Exception as error:
            return _native_book_fallback(
                kfx_path,
                voucher_path,
                plugin_dir,
                cache_dir,
                serial,
                f"page key extraction failed: {error}",
            )

        valid, validation_error = _validate_page_key(kfx_path, page_key)
        if not valid:
            return _native_book_fallback(
                kfx_path,
                voucher_path,
                plugin_dir,
                cache_dir,
                serial,
                validation_error,
            )

        book_id = _derive_book_id(voucher_path)

        # Step 9: Update drm_keys.json (merge into existing or create new)
        book_id, key_ids = _cache_page_key(
            cache_dir, serial, kfx_path, voucher_path, voucher_key, page_key
        )

        return {"ok": True, "book_id": book_id, "encryption_key_ids": key_ids}


def _load_key_cache(cache_path):
    """Load an existing drm_keys.json, or return None if not found."""
    if not os.path.isfile(cache_path):
        return None
    try:
        with open(cache_path, "r") as f:
            return json.load(f)
    except (json.JSONDecodeError, OSError):
        return None


def _read_device_serial():
    """Read and normalize the Kindle serial from /proc/usid.

    Some firmware versions append line endings or other non-serial bytes to
    this proc file. The DRM SDK expects the alphanumeric DSN only.
    """
    try:
        with open("/proc/usid", "r") as f:
            raw_serial = f.read()
    except FileNotFoundError:
        raise RuntimeError("/proc/usid not found — not running on a Kindle device?")

    serial = "".join(char for char in raw_serial if char.isascii() and char.isalnum())
    if not serial:
        raise RuntimeError("Device serial is empty or invalid (/proc/usid)")
    return serial


def _extract_keys_with_hook(serial, vouchers, plugin_dir, secrets, probe=None):
    """Run the Kindle JVM with LD_PRELOAD hook to capture AES keys.

    Newer firmware may hold several account secrets; each gets its own JVM
    run because the SDK binds a single ACCOUNT_SECRET per run. The hook
    appends, so key candidates accumulate in the log across runs and the
    caller's voucher trial-decryption picks the working one. When ``probe``
    is supplied, stop after the first run whose captured keys satisfy it.
    """
    hook_path = os.path.join(plugin_dir, "lib", "crypto_hook.so")
    jar_path = os.path.join(plugin_dir, "lib", "KFXVoucherExtractor.jar")

    if not os.path.isfile(hook_path):
        raise FileNotFoundError(f"crypto_hook.so not found: {hook_path}")
    if not os.path.isfile(jar_path):
        raise FileNotFoundError(f"KFXVoucherExtractor.jar not found: {jar_path}")

    # Clear the key log once, before the first run; candidates from every
    # per-secret run accumulate in the same log afterwards.
    try:
        os.remove(_KEY_LOG_PATH)
    except OSError:
        pass

    java_launcher = _find_java_launcher()

    env = os.environ.copy()
    preloads = [hook_path]
    # Legacy phoneME/cvm needed this helper for JNI libraries loaded with dlopen.
    # Corretto/OpenJDK (Java 21 on PW6/Bellatrix4) does not ship or need it.
    if java_launcher.endswith("/cvm") and os.path.isfile(_CVM_DLOPEN_GLOBAL):
        preloads.append(_CVM_DLOPEN_GLOBAL)
    env["LD_PRELOAD"] = ":".join(preloads)
    env["LD_LIBRARY_PATH"] = "/usr/lib:/usr/java/lib"

    last_error = None
    succeeded = False
    for secret in secrets or [None]:
        cmd = [
            java_launcher,
            "-Djava.library.path=/usr/lib:/usr/java/lib",
            "-cp", jar_path + ":/opt/amazon/ebook/lib/YJReader-impl.jar",
            "KFXVoucherExtractor",
            serial,
        ]
        if secret is not None:
            cmd += ["--acsr", secret]
        cmd += vouchers

        result = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60)

        if result.returncode != 0:
            combined = result.stderr + "\n" + result.stdout
            # Parse for known failure modes and return user-friendly messages
            if "NoSuchFileException" in combined and "acsr" in combined:
                raise RuntimeError(
                    "Your Kindle is not registered to an Amazon account. "
                    "Register your device, run Refresh Book Access, "
                    "then you can deregister again."
                )
            if "NoSuchFileException" in combined and "/proc/usid" in combined:
                raise RuntimeError(
                    "Device serial not found (/proc/usid). "
                    "This feature only works on Kindle devices."
                )
            last_error = RuntimeError(
                f"Java DRM runtime failed (exit {result.returncode}): "
                f"{result.stderr}\n{result.stdout}"
            )
            continue

        if "All vouchers attached" not in result.stdout:
            last_error = RuntimeError(f"voucher extraction may have failed: {result.stdout}")
            continue

        succeeded = True
        if probe is not None and probe():
            return

    # One successful run is enough: a later secret's failure must not
    # discard the key candidates already captured for earlier ones.
    if not succeeded and last_error is not None:
        raise last_error


def _parse_captured_keys(log_path):
    """Read the crypto_keys.log and extract AES-256 keys."""
    try:
        with open(log_path, "r") as f:
            data = f.read()
    except FileNotFoundError:
        return []

    keys = []
    for line in data.splitlines():
        m = _AES_KEY_RE.match(line)
        if not m:
            continue

        key_hex = m.group(1)
        iv_hex = m.group(2)

        # Skip the shared metadata key
        if key_hex.startswith(_SHARED_METADATA_KEY_PREFIX):
            continue

        key = bytes.fromhex(key_hex)
        iv = bytes.fromhex(iv_hex) if iv_hex != "none" else None

        keys.append({"key": key, "iv": iv})

    return keys


def _find_voucher_key(voucher_path, captured_keys):
    """Find the AES-256 key that decrypts the given voucher."""
    if not captured_keys:
        return None

    # Try each key to find which one decrypts the voucher
    with open(voucher_path, "rb") as f:
        voucher_data = f.read()

    for captured in captured_keys:
        if len(captured["key"]) != 32:
            continue
        try:
            _extract_page_key_from_data(voucher_data, captured["key"])
            return captured["key"]
        except Exception:
            continue

    return None


def _extract_page_key(voucher_path, aes256_key):
    """Read a voucher file, decrypt it, and extract the 16-byte page key."""
    with open(voucher_path, "rb") as f:
        voucher_data = f.read()
    return _extract_page_key_from_data(voucher_data, aes256_key)


def _extract_page_key_from_data(voucher_data, aes256_key):
    """Decrypt voucher data and extract the 16-byte page key.

    The voucher is an ION structure (VoucherEnvelope → Voucher → cipher_text + cipher_iv).
    We decrypt the cipher_text with AES-256-CBC using the captured key, then find
    the page key by looking for the "RAW" marker in the plaintext.
    """
    from Crypto.Cipher import AES

    # Parse the voucher ION to get ciphertext and cipher_iv
    ciphertext, cipher_iv = _parse_voucher(voucher_data)

    if len(ciphertext) % AES.block_size != 0:
        raise ValueError("ciphertext not aligned to block size")

    # Decrypt with AES-256-CBC
    cipher = AES.new(aes256_key, AES.MODE_CBC, cipher_iv[:16])
    plaintext = cipher.decrypt(ciphertext)

    # Remove PKCS7 padding
    if not plaintext:
        raise ValueError("empty plaintext")
    pad = plaintext[-1]
    if pad == 0 or pad > AES.block_size:
        raise ValueError("invalid PKCS7 padding")
    plaintext = plaintext[:-pad]

    # Find page key: look for "RAW" marker
    # After "RAW": 9d ae 90 <16-byte key> (ION annotation header + blob)
    raw_idx = plaintext.find(b"RAW")
    if raw_idx < 0:
        raise ValueError("no RAW marker found in decrypted voucher")

    # The Go code: key_offset = raw_pos + 6
    # "RAW" (3 bytes) + 3 bytes of ION type descriptor
    key_offset = raw_idx + 6
    if key_offset + 16 > len(plaintext):
        raise ValueError("not enough data after RAW marker for page key")

    return plaintext[key_offset:key_offset + 16]


def _parse_voucher(voucher_data):
    """Parse a voucher file to extract ciphertext and cipher_iv.

    The voucher is a two-layer ION structure:
    - Outer: VoucherEnvelope with a "voucher" lob field
    - Inner: Voucher with "cipher_text" and "cipher_iv" fields

    We use a simple binary scan approach instead of a full ION parser,
    since we only need two specific fields.
    """
    from dedrm.ion import BinaryIonParser, addprottable

    # Parse outer envelope
    envelope = BinaryIonParser(BytesIO(voucher_data))
    addprottable(envelope)
    envelope.reset()

    if not envelope.hasnext():
        raise ValueError("empty voucher envelope")
    envelope.next()  # skip to struct

    inner_voucher_data = None
    envelope.stepin()
    while envelope.hasnext():
        envelope.next()
        if envelope.getfieldname() == "voucher":
            inner_voucher_data = envelope.lobvalue()
    envelope.stepout()

    if not inner_voucher_data:
        raise ValueError("voucher envelope has no inner voucher")

    # Parse inner voucher for cipher_text and cipher_iv
    inner = BinaryIonParser(BytesIO(inner_voucher_data))
    addprottable(inner)
    inner.reset()

    if not inner.hasnext():
        raise ValueError("empty inner voucher")
    inner.next()  # skip to struct

    ciphertext = None
    cipher_iv = None

    inner.stepin()
    while inner.hasnext():
        inner.next()
        fname = inner.getfieldname()
        if fname == "cipher_text":
            ciphertext = inner.lobvalue()
        elif fname == "cipher_iv":
            cipher_iv = inner.lobvalue()
    inner.stepout()

    if ciphertext is None:
        raise ValueError("voucher missing cipher_text")
    if cipher_iv is None:
        raise ValueError("voucher missing cipher_iv")

    return ciphertext, cipher_iv


def _derive_book_id(voucher_path):
    """Extract a book identifier from a voucher path.

    E.g., /mnt/us/documents/Book_B003VIWNQW.sdr/assets/voucher → B003VIWNQW
    """
    # Walk up: voucher → assets → <name>.sdr
    sdr_dir = os.path.dirname(os.path.dirname(voucher_path))
    base = os.path.basename(sdr_dir)
    name = os.path.splitext(base)[0]

    # Try to extract ASIN-like ID from trailing pattern
    parts = name.rsplit("_", 1)
    if len(parts) >= 2 and len(parts[-1]) == 10 and parts[-1].isalnum():
        return parts[-1]

    return name
