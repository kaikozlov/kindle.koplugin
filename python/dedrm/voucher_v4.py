"""Voucher key derivation for VoucherEnvelope versions 10001+.

Voucher versions from 10001 on do not derive their key by permuting a shared
secret built from the device serial. They hand the lock parameter values to a
routine that returns both the HMAC key and the HMAC message, so an
``ACCOUNT_SECRET`` lock parameter is required and the message is no longer the
constant ``b"PIDv3"``.

The account secret is stored on the device at ``/var/local/java/prefs/acsr``,
wrapped as base64 of base64 of an IV and an AES-CBC ciphertext under a firmware
constant key. ``unwrap_account_secret`` recovers the 40 character secret and
``derive_key_candidates`` builds the voucher AES keys for one envelope.

The derivation below is ported from Satsuoni/DeDRM_tools (``DeDRM_plugin/ion.py``,
including the account-secret voucher work merged in PR #135). It is kept in its
own module so the on-device helper can use it without a JVM: the Kindle SDK on
firmware 5.20.x refuses to attach these vouchers (``ErrorCode:48``), while the
derivation is pure Python and needs no device code at all.
"""

import base64
import collections
import hashlib
import hmac

from Crypto.Cipher import AES

# The device keeps the ACCOUNT_SECRET for its own DRM key derivation wrapped
# under this key, in a file called acsr. The wrapping key is a firmware
# constant, not per-device.
ACSR_WRAP_KEY = b"e35f5062f97cc8b1244f6f1a2414e31c"

# The two shapes an account secret has once it is out of its wrapping: the 40
# character form the device stores, and the 30 bytes a base build's base64
# decoding gives.
ACCOUNT_SECRET_LENGTHS = (30, 40)

# VoucherEnvelope versions from 10001 on use this derivation. The boundary is
# the ION symbol range kfxlib accepts, not a verified property of every version
# in it.
NEW_KEY_DERIVATION_VERSIONS = range(10001, 11111)

_HEX_CHARS = set("0123456789abcdefABCDEF")


def _pkcs7_unpad(data, block_size=16):
    if not data or len(data) % block_size:
        raise ValueError("ciphertext is not a whole number of blocks")
    pad = data[-1]
    if pad == 0 or pad > block_size:
        raise ValueError("invalid padding")
    return data[:-pad]


def unwrap_account_secret(value):
    """Return the account secrets a single acsr value can yield.

    The device writes base64 of base64 of ``IV || AES-CBC(secret)``. Some
    firmware versions store the secret already unwrapped instead, so a 40
    character hex string and a raw 30 byte secret are accepted as they stand.
    Both bytes and str input are accepted, as are extra base64 layers.
    """
    if isinstance(value, str):
        value = value.encode("latin-1", "ignore")
    value = bytes(value).strip()
    if not value:
        return []

    candidates = []

    def remember(item):
        if not item:
            return
        if len(item) == 40 and all(chr(byte) in _HEX_CHARS for byte in item):
            if item not in candidates:
                candidates.append(item)
        elif len(item) == 30 and all(0x20 <= byte <= 0x7E for byte in item):
            if item not in candidates:
                candidates.append(item)

    remember(value)

    decoded = value
    for _ in range(4):
        try:
            decoded = base64.b64decode(b"".join(decoded.split()), validate=False)
        except Exception:
            break
        if len(decoded) < 32 or decoded == value:
            remember(decoded)
            break
        remember(decoded)
        if len(decoded) % 16:
            continue
        try:
            aes = AES.new(ACSR_WRAP_KEY, AES.MODE_CBC, decoded[:16])
            secret = _pkcs7_unpad(aes.decrypt(decoded[16:]))
        except Exception:
            continue
        remember(secret)

    return candidates


def unwrap_account_secrets(acsr):
    """Return every account secret carried by an acsr file's contents."""
    if isinstance(acsr, (bytes, bytearray, str)):
        values = [acsr]
    else:
        values = list(acsr)

    secrets = []
    for value in values:
        if isinstance(value, str):
            value = value.encode("latin-1", "ignore")
        for part in bytes(value).replace(b";", b",").split(b","):
            for secret in unwrap_account_secret(part):
                if secret not in secrets:
                    secrets.append(secret)
    return secrets


def derive_key_candidates(lock_parameter_values, version, voucher_id=""):
    """Voucher AES keys to try for one 10001+ envelope.

    ``lock_parameter_values`` maps the envelope's lock parameter names to their
    values as bytes (``ACCOUNT_SECRET`` and/or ``CLIENT_ID``). Each derivation
    profile is tried because the envelope does not record which SDK build made
    it, and the key builder's row count comes from the voucher id. Returns a
    list of 32 byte keys; nothing here proves one of them is right.
    """
    if version not in NEW_KEY_DERIVATION_VERSIONS:
        return []

    keys = []
    if lock_parameter_values:
        rows = _voucher_rows(voucher_id)
        row_counts = (rows,) if rows is not None else FLATTEN_ROW_CANDIDATES
        for profile in DERIVATION_PROFILES:
            for row_count in row_counts:
                candidate = (profile if row_count == profile.flatten_rows
                             else DerivationProfile(profile.name, row_count, row_count,
                                                    profile.alphabet,
                                                    profile.passthrough_hex_secret))
                hmac_key = obfuscate4(lock_parameter_values, version, candidate)
                message = message4(lock_parameter_values, version, candidate, voucher_id)
                key = hmac.new(hmac_key, message, digestmod=hashlib.sha256).digest()
                if key not in keys:
                    keys.append(key)
    else:
        voucher_key = obfuscate4_voucher_id(voucher_id, version)
        if voucher_key is not None:
            message = message4(lock_parameter_values, version, None, voucher_id)
            key = hmac.new(voucher_key, message, digestmod=hashlib.sha256).digest()
            if key not in keys:
                keys.append(key)
    return keys


MESSAGE_PREFIX = b"hsrevf43is ds_"
MESSAGE_SUFFIX = b"-89kndeh83n303"
MESSAGE_ALPHABET = ".e7G270E7VaO8098SaAm8062wmmAm1SFOMAy"
MESSAGE_MULTIPLIERS = [28, 88, 28, 100, 35, 118, 271, 231, 184, 240,
                       40, 120, 105, 132, 290, 52, 60, 31, 171, 49]

# One of the library builds that arrived with the B00 serial vouchers opens its message
# vector with this run of characters instead. Its prefix, suffix and multiplier table are
# byte identical to MESSAGE_PREFIX, MESSAGE_SUFFIX and MESSAGE_MULTIPLIERS, so this is
# the only string that differs; the first 36 entries of the vector the device shuffles
# are the ords of this run rather than of MESSAGE_ALPHABET.
MESSAGE_ALPHABET_B = ".eDV5AD_4j.VoAB8H.OmoA35FmmOm1F9dOCx"

# The other two of those three vouchers open their message vector with a run of their own,
# so the three captures between them disagree on all three of the constants a build fixes
# and no two share a profile. Both runs below were recovered by inverting message4()'s
# shuffle and heap walk against the HMAC message the library emitted for its own voucher,
# and each reproduces that message byte for byte, as MESSAGE_ALPHABET_B does for
# B00I765ZEU. _shuffle is not one to one in the alphabet once the body is fixed, so what
# is pinned is a member of the class the capture admits rather than necessarily the run
# itself; the body is the account secret and the client id, so this is exact for the
# device these came from and would have to be re-derived for another serial.
MESSAGE_ALPHABET_C = ".Fe06z2J570N729.kz5z82f63zz5m1jijZ1i"
MESSAGE_ALPHABET_D = ".e-Jjh0RBjdJhjB1VdDuLj7iAnuDm1T6SECX"

# The message vector's opening run is not a constant of a build after all: the library
# picks its 36 characters out of a 64 character source it builds from the voucher's own
# id, so what a voucher opens with follows from the voucher rather than from the library
# that made it. MESSAGE_ALPHABET and its three variants stand in for what that rule
# builds when a voucher carries no id to build one from; where a run and the rule
# disagree, the run is a member of the class the inversion admitted rather than the run
# the library built, which is what the note above says of MESSAGE_ALPHABET_C and
# MESSAGE_ALPHABET_D.
#
# VOUCHER_ID_PREFIX heads every voucher id. SOURCE_SEED is the run the source starts as,
# permuted by SOURCE_ROUNDS swaps each driven by one byte of the id. MESSAGE_STREAM is a
# fixed 36 character run of the library's, holding next to the message builder's own
# fixed strings, whose 18 pairs decide which 36 of the source's positions are read.
# [the id laws take any non-empty id, so gating on the prefix would reject one the library reads]
VOUCHER_ID_PREFIX = b"amzn1.drm-voucher.v1."
SOURCE_SEED = b"0Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh-8Ii9JjKkLlMmNnOoPpQqR_rSsTtUuVvWwXxYyZz"
SOURCE_ROUNDS = 22
MESSAGE_STREAM = b"dhbi934l3irje98rjnfne949fdnfankANSDW"


def _voucher_id_bytes(voucher_id):
    """The id as bytes, or None when there is no id to read.

    Only an empty id is skipped. The library's id laws fold every character of any non-empty id
    and nothing in them distinguishes one spelling from another, so gating on the prefix this
    pipeline expects would build no alphabet and read no row count for an id it would have read.
    """
    if isinstance(voucher_id, str):
        voucher_id = voucher_id.encode('ASCII')
    if not isinstance(voucher_id, bytes) or not voucher_id:
        return None
    return voucher_id

# The device keeps the ACCOUNT_SECRET for its own DRM key derivation wrapped under this
# key, in a file called acsr. The wrapping key is a firmware constant, not per-device.
ACSR_WRAP_KEY = b"e35f5062f97cc8b1244f6f1a2414e31c"
# The two shapes an account secret has once it is out of its wrapping: the 40 character form
# the app stores, and the 30 bytes a base build's base64 decode turns that form into. The
# derivation accepts either.
ACCOUNT_SECRET_LENGTHS = (30, 40)

FLATTEN_XOR = 9
FLATTEN_ROWS = 9

# The row count is not fixed per build: captures from one build and one credential, with
# only the voucher id changed, produce keys of five different lengths, and each length
# belongs to exactly one (xor, rows) pair in which the two agree and range over these five.
# The device reads the count out of the voucher id; _voucher_rows() recomputes it, and
# these are the counts offered when there is no id to read.
FLATTEN_ROW_CANDIDATES = (1, 3, 5, 7, 9)
FACTOR_E = (2, 3, 5, 7)


class DerivationProfile(object):
    """One library build's constants for obfuscate4() and message4().

    A voucher carries its lock parameter values and its version, and says nothing about
    which build of the SDK produced it, so the properties builds have been observed to
    disagree on travel together as one profile:

    flatten_xor and flatten_rows shape the key builder's flatten vector,
    alphabet is the run of characters the message vector opens with when there is no
    voucher id to build one from, and
    passthrough_hex_secret says how a 40 character ACCOUNT_SECRET, the form
    unwrap_account_secret returns, is read: a build either uses it as it stands or
    base64 decodes it like any other encoded secret, which turns those 40 characters
    into the 30 bytes they spell.

    passthrough_hex_secret is a constant a build fixes; the alphabet is not one of them,
    and neither is the row count. message4() prefers the run _voucher_alphabet() builds
    from the voucher's id and reaches for profile.alphabet when the voucher does not carry
    an id it can read, and decryptvoucher() takes the row count from _voucher_rows() the
    same way, falling back to every FLATTEN_ROW_CANDIDATES count when there is no id.
    """

    def __init__(self, name, flatten_xor, flatten_rows, alphabet, passthrough_hex_secret):
        self.name = name
        self.flatten_xor = flatten_xor
        self.flatten_rows = flatten_rows
        self.alphabet = alphabet
        self.passthrough_hex_secret = passthrough_hex_secret

    def __repr__(self):
        return "DerivationProfile(%r)" % (self.name,)


# Every profile below was checked against output captured from the library it describes:
# "pw4" against the firmware's own HMAC key and message for the real credential, "pr135"
# against the key and message the library shipped in pr135-files.zip emitted for every
# lock parameter combination tried against it, and the three named for the voucher each was
# taken from against that voucher's own key and message. decryptvoucher() offers a
# candidate built under each, because nothing in the voucher says which library to use.
#
# The last three read the 40 character secret unwrap_account_secret returns as it stands,
# which is the form the plugin holds: under that reading each reproduces the key and the
# message in its capture. pr135 and b00i765zeu agree on MESSAGE_ALPHABET_B and on the
# flatten pair and still are not one build: pr135 base64 decodes the secret its own
# harness handed it, and the capture behind b00i765zeu does not.
DERIVATION_PROFILES = (
    DerivationProfile("pw4", FLATTEN_XOR, FLATTEN_ROWS, MESSAGE_ALPHABET, True),
    DerivationProfile("pr135", 3, 3, MESSAGE_ALPHABET_B, False),
    DerivationProfile("b00i765zeu", 3, 3, MESSAGE_ALPHABET_B, True),
    DerivationProfile("b00cvs2j80", 9, 9, MESSAGE_ALPHABET_C, True),
    DerivationProfile("b00spvpx2g", 1, 1, MESSAGE_ALPHABET_D, True),
)


def _derivation_profile(profile):
    """The profile to derive under, defaulting to the first one tried."""
    return DERIVATION_PROFILES[0] if profile is None else profile


def obfuscate4(lockparamvalues, version, profile=None):
    """HMAC key for a VoucherEnvelope version in NEW_KEY_DERIVATION_VERSIONS.

    Unlike obfuscate()/obfuscate2()/obfuscate3(), which permute one shared secret string,
    these versions read the lock parameter values themselves, so the result's length
    depends on the bytes of the ACCOUNT_SECRET and CLIENT_ID values rather than only on
    the length of the shared string.

    lockparamvalues maps the lock parameter name to its value as bytes: ACCOUNT_SECRET is
    the account secret and CLIENT_ID the device serial. Either may be absent, and is read
    as empty: a voucher can carry a client id with no account secret, which is what the
    versions on Kindles that were never given one look like. version selects the
    derivation, and is unused here because versions in this range share one. profile
    selects the library build to derive under, and defaults to the first of
    DERIVATION_PROFILES; see DerivationProfile for what differs between them.
    """
    profile = _derivation_profile(profile)
    body = _key_body(_decode_account_secret(lockparamvalues.get("ACCOUNT_SECRET", b""),
                                            profile),
                     lockparamvalues.get("CLIENT_ID", b""))
    return _emit(_modulus_runs(body, profile))


def _emit(runs):
    """Walk modulus runs into key material, the way the device's key builder does.

    Each modulus contributes its factors, then every round emits the whole accumulator
    under the modulus, except that the last round of the last modulus reaches only the
    loop exit and every last round into a new modulus emits under that new modulus.
    """
    out = bytearray()
    accumulator = []
    previous = 2
    for index, (modulus, rounds) in enumerate(runs):
        # k carries over from the previous modulus, starting at 2: a scan at k == 1 can
        # only return the modulus itself, and a run after a modulus of 0 starts at 0.
        for factor in _factors(modulus, previous):
            accumulator.append(factor)
            out.append(factor & 0xFF)
        last = index == len(runs) - 1
        following = modulus if last else runs[index + 1][0]
        for round_index in range(rounds - 1 if last else rounds):
            emit_modulus = following if round_index == rounds - 1 else modulus
            for i, value in enumerate(accumulator):
                out.append(((value * (emit_modulus + 1)) & 0xFFFF ^ (emit_modulus ^ i)) & 0xFF)
        previous = modulus
    return bytes(out)


def obfuscate4_voucher_id(voucher_id, version):
    """HMAC key for a 10001+ voucher that declares no lock parameters.

    Such a voucher leaves the key builder nothing to read from the lock parameters, so
    the device flattens the voucher id itself instead: ((byte & xor) * (byte | xor) *
    (byte ^ xor)) % 500 for every byte of the id, where xor is the row count the id also
    names, and then walks those values as moduli the same way obfuscate4() walks its
    body's. The result reads neither the account secret nor the client id, so a voucher
    locked this way decrypts without either. Returns None when there is no id to read.
    """
    voucher_id = _voucher_id_bytes(voucher_id)
    if voucher_id is None:
        return None
    xor = _voucher_rows(voucher_id)
    if xor is None:
        return None
    values = [((byte & xor) * (byte | xor) * (byte ^ xor)) % 500 for byte in voucher_id]
    return _emit(_runs_from_values(values))


def _modulus_runs(body, profile=None):
    """The distinct flatten values ascending, each with its multiplicity."""
    profile = _derivation_profile(profile)
    return _runs_from_values(_flatten(body, profile))


def _runs_from_values(values):
    """The distinct values ascending, each with its multiplicity."""
    runs = []
    for value in sorted(values):
        if runs and runs[-1][0] == value:
            runs[-1][1] += 1
        else:
            runs.append([value, 1])
    return [tuple(run) for run in runs]


def _flatten(body, profile=None):
    """The profile's flatten of every byte of the body: ((byte << k) ^ xor) % 500."""
    profile = _derivation_profile(profile)
    return [((byte << k) ^ profile.flatten_xor) % 500
            for k in range(profile.flatten_rows) for byte in body]


def _signed_remainder(a, b):
    """The remainder with the dividend's sign, as the device's integer division gives it.

    Python's % takes the divisor's sign, so it can't express this: -3 % 33 is 30 here and -3 on
    the device, and the factor scan depends on the difference.
    """
    remainder = abs(a) % abs(b)
    return -remainder if a < 0 else remainder


def _signed_gcd(a, b):
    """The factor scan's Euclidean loop, which can return a negative divisor.

    The device keeps whatever sign its remainder sequence lands on, so a negative result is
    common and the caller rejects it by testing against one. That rejection has to be
    reproduced, not repaired: the magnitude admits factors the device never accepts and
    reorders the rest.
    """
    if b == 0:
        return a
    previous, current = a, b
    while True:
        remainder = _signed_remainder(previous, current)
        previous = current
        if remainder == 0:
            return current
        current = remainder


def _factors(modulus, first_k):
    """The factors a modulus contributes, in the order the device accepts them.

    For each k ascending the device takes every e with k^2 == e^2 (mod modulus) whose
    gcd(k - e, modulus) is above one, in the order FACTOR_E lists them, and each distinct
    factor is accepted once per scan.
    The gcd is the signed one; see _signed_gcd for why the sign decides acceptance.
    """
    accepted = []
    for k in range(first_k, modulus):
        for e in FACTOR_E:
            if (k * k - e * e) % modulus:
                continue
            factor = _signed_gcd(k - e, modulus)
            if factor > 1 and factor not in accepted:
                accepted.append(factor)
    return accepted


def message4(lockparamvalues, version, profile=None, voucher_id=None):
    """HMAC message for a VoucherEnvelope version in NEW_KEY_DERIVATION_VERSIONS.

    Takes the same lockparamvalues argument as obfuscate4(), and the same profile: the
    message and the key are built under one library build's constants, not one of each.
    voucher_id is the envelope's voucher id when the caller has it, and it decides the 36
    characters the message opens with; profile.alphabet stands in when there is no id to
    build those characters from. Returns bytes.

    The message is the concatenation of the decimal renderings of a vector of 32 bit
    values, in the order a breadth first walk of an implicit binary heap visits them.
    """
    profile = _derivation_profile(profile)
    body = _message_body(_decode_account_secret(lockparamvalues.get("ACCOUNT_SECRET", b""),
                                                profile),
                         lockparamvalues.get("CLIENT_ID", b""))
    vector = _message_vector(body, profile, voucher_id)
    order = _heap_walk_order(len(vector))
    return ''.join(str(vector[i]) for i in order).encode('ASCII')


def _decode_account_secret(account_secret, profile=None):
    """The account secret as the device's key and message builders receive it, as bytes.

    The acsr file holds the secret base64 encoded, so it is decoded here. What differs
    between library builds is the unwrapped form: most of the profiles below use the 40
    hex characters unwrap_account_secret() returns as they stand, while pr135 base64
    decodes them like any other encoded secret, which turns those 40 characters into the
    30 bytes they spell. profile decides which reading applies; see DerivationProfile.
    """
    profile = _derivation_profile(profile)
    if isinstance(account_secret, str):
        account_secret = account_secret.encode('ASCII')
    if profile.passthrough_hex_secret and _is_account_secret(account_secret):
        return account_secret
    return _b64decode_whole_groups(account_secret)


def _is_account_secret(value):
    """Whether value is an already unwrapped account secret. value must be bytes.

    The unwrapped secret is 40 lowercase hex characters, and every one of them is also a
    base64 digit, so this shape alone does not say how the value is to be read: that is
    what DerivationProfile.passthrough_hex_secret decides.
    [the check below takes upper case digits too, so case is not part of the shape]
    """
    return (len(value) == 40
            and all(c in b'0123456789abcdefABCDEF' for c in value))


def _key_body(account_secret, client_id):
    """The bytes the HMAC key is built from: the account secret then the client id."""
    return account_secret + client_id


def _message_body(account_secret, client_id):
    """The bytes the HMAC message is built from: the key body inside fixed padding."""
    return MESSAGE_PREFIX + _key_body(account_secret, client_id) + MESSAGE_SUFFIX


def _b64decode_whole_groups(value):
    """Decode the account secret the way the device does.

    The device decodes as many whole 4 character groups as the string holds and ignores
    any remainder, so a 5 character secret decodes to the same bytes as its first 4.
    """
    return base64.b64decode(value[:(len(value) // 4) * 4])


def _voucher_alphabet(voucher_id):
    """The 36 characters the message vector opens with for this voucher, or None.

    voucher_id is the envelope's voucher id, the string VOUCHER_ID_PREFIX heads. An id
    of any other shape builds nothing, so None tells the caller to fall back to the run
    the profile carries.
    [any non-empty id builds a run too]
    """
    voucher_id = _voucher_id_bytes(voucher_id)
    if voucher_id is None:
        return None
    source = _voucher_source(voucher_id)
    return bytes(source[i] for i in _message_picks(source)).decode('ASCII')


def _voucher_rows(voucher_id):
    """The row count the key builder flattens over, read out of the voucher id, or None.

    The device starts an accumulator at ten and folds every character of the id through
    acc = ((c << (c & 1)) ^ acc) % 10, replacing a zero with three; the result is the count.
    An id of any other shape reads no count, so None tells the caller to fall back to the
    counts FLATTEN_ROW_CANDIDATES names.
    [any non-empty id reads a count]
    """
    voucher_id = _voucher_id_bytes(voucher_id)
    if voucher_id is None:
        return None
    acc = 10
    for byte in voucher_id:
        acc = ((byte << (byte & 1)) ^ acc) % 10
        if acc == 0:
            acc = 3
    return acc


def _voucher_source(voucher_id):
    """The 64 character run the message vector's opening 36 are picked out of.

    SOURCE_SEED is swapped SOURCE_ROUNDS times, each swap driven by the next byte of the
    id and the byte of the seed it lands on. The id's characters in first appearance
    order are then written in front of the seed's characters the id does not hold, and
    the run is cut back to the seed's length.
    """
    seed = bytearray(SOURCE_SEED)
    acc = 1
    for k in range(SOURCE_ROUNDS):
        i = 3 * k
        acc ^= voucher_id[i % len(voucher_id)] ^ seed[i]
        j = (i ^ acc) & 0x3f
        seed[i], seed[j] = seed[j], seed[i]
    head = []
    seen = set()
    for byte in voucher_id:
        if byte not in seen:
            seen.add(byte)
            head.append(byte)
    tail = [byte for byte in seed if byte not in seen]
    return bytes((head + tail)[:len(SOURCE_SEED)])


def _message_picks(source):
    """The 36 positions in source the message vector's opening run reads, in order."""
    picks = []
    """
    source is read as an 8 by 8 grid. MESSAGE_STREAM holds 18 character pairs, and for
    each pair the library walks the grid in row order until it has met both of the pair's
    characters, taking the first of each. Those two positions are then mixed into the
    two picks: characters found on one row have their columns stepped forward, characters
    found in one column have their rows stepped forward, and otherwise the picks cross.

    A character the grid does not hold has no position to be found, so the walk runs off
    the end of the grid and both positions fall back to ones read out of the pair's own
    bytes instead.
    """
    for k in range(0, len(MESSAGE_STREAM), 2):
        first, second = MESSAGE_STREAM[k], MESSAGE_STREAM[k + 1]
        rowa, cola, rowb, colb = _find_pair(source, first, second)
        if rowa == rowb:
            picks += [rowa * 8 + ((cola + 1) & 7), rowb * 8 + ((colb + 1) & 7)]
        elif cola == colb:
            picks += [((rowa + 1) & 7) * 8 + cola, ((rowb + 1) & 7) * 8 + colb]
        else:
            picks += [rowa * 8 + colb, rowb * 8 + cola]
    return picks


def _find_pair(source, first, second):
    """Where the two characters sit in source, as four row/column values.

    Returns them as (row, column) of first then of second, or the positions the pair's
    own bytes name when either character is missing from the grid: first's low bit and
    second's low two bits for the first position, second modulo six and first's low three
    bits for the second.
    """
    positions = [None, None]
    for i, byte in enumerate(source):
        if positions[0] is None and byte == first:
            positions[0] = (i >> 3, i & 7)
        if positions[1] is None and byte == second:
            positions[1] = (i >> 3, i & 7)
        if positions[0] is not None and positions[1] is not None:
            return positions[0] + positions[1]
    return first & 1, second & 3, second % 6, first & 7


def _message_vector(body, profile=None, voucher_id=None):
    """The vector the message is rendered from, given the wrapped lock parameter values."""
    profile = _derivation_profile(profile)
    alphabet = _voucher_alphabet(voucher_id)
    if alphabet is None:
        alphabet = profile.alphabet
    values = [ord(c) for c in alphabet]
    values += [MESSAGE_MULTIPLIERS[c % 10] * c for c in body]
    _shuffle(values)
    return values + _trickle(values)


def _shuffle(values):
    """Swap each entry with a data dependent partner, in place.

    Position k is swapped values[k] % 10 times, re-read after every swap, and the partner
    is (k << (n % 3)) % len(values) for the decreasing counter n.
    """
    length = len(values)
    for k in range(length):
        n = values[k] % 10
        while n:
            j = (k << (n % 3)) % length
            values[k], values[j] = values[j], values[k]
            n -= 1


def _trickle(values):
    """The appended part: a monotonic stack over the vector, emitting differences."""
    stack = []
    out = []
    j = 0
    while j < len(values):
        if stack and values[stack[-1]] < values[j]:
            popped = values[stack.pop()]
            if stack:
                top = stack[-1]
                out.append((min(values[j], values[top]) - popped) * (j - top - 1))
        else:
            stack.append(j)
            j += 1
    return out


def _heap_walk_order(n):
    """Breadth first walk of an implicit binary heap from its middle, without repeats."""
    queue = collections.deque([n // 2])
    seen = [False] * n
    order = []
    while queue:
        i = queue.popleft()
        if seen[i]:
            continue
        seen[i] = True
        order.append(i)
        for j in (2 * i + 1, 2 * i + 2, (i - 1) >> 1 if i else -1):
            if 0 <= j < n and not seen[j]:
                queue.append(j)
    return order
