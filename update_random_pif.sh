#!/usr/bin/env bash
#
# SPDX-FileCopyrightText: 2026 Neoteric OS
# SPDX-License-Identifier: Apache-2.0
#

cd "$(dirname "$0")" || exit 1

python3 - <<'EOF'
import urllib.request
import re
import json
import random
import struct
import sys
import os
import zlib
from collections import Counter

def get_html(url, timeout=15, extra_headers=None):
    headers = {'User-Agent': 'Mozilla/5.0'}
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, headers=headers)
    try:
        return urllib.request.urlopen(req, timeout=timeout).read().decode('utf-8')
    except Exception as e:
        print(f"Error fetching {url}: {e}", file=sys.stderr)
        sys.exit(1)

out_file = "gms_certified_props.json"

# Minimum required DEVICE_INITIAL_SDK_INT (API 32 = Android 12L)
MIN_INITIAL_SDK = 32
# Minimum required target build ID (DP11.261109.008.A1 / incremental 17161117) or newer
MIN_BUILD_ID = "DP11.261109.008.A1"
MIN_BUILD_INCREMENTAL = 17161117

try:
    with open(out_file, "r") as f:
        existing_meta = json.load(f)
except Exception as e:
    print(f"Could not load existing {out_file}! Make sure it exists in the same folder as the script.")
    sys.exit(1)

print("Fetching latest Android versions...")
versions_html = get_html("https://developer.android.com/about/versions")
# Only whole-number version links (e.g. /about/versions/17), deduplicated.
nums = sorted({int(n) for n in re.findall(r'/about/versions/([0-9]+)(?=["/#?\']|$)', versions_html)})
if not nums:
    print("Could not find any Android version links.")
    sys.exit(1)
latest_version = str(nums[-1])  # numeric max, used to fetch the current supported Pixel device list
latest_build_url = f"https://developer.android.com/about/versions/{latest_version}"
print(f"Latest Android preview/version page: {latest_version}")

print("Fetching latest factory image info...")
latest_html = get_html(latest_build_url)
factory_url_match = re.search(r'href="([^"]*download[^"]*)"', latest_html)
if not factory_url_match:
    print("Could not find factory image download link.")
    sys.exit(1)

factory_link = factory_url_match.group(1)
if factory_link.startswith("http"):
    factory_url = factory_link
else:
    factory_url = "https://developer.android.com" + factory_link
factory_html = get_html(factory_url)

def version_str_to_api(v_str, api_map):
    """Dynamically map an Android version string (e.g. '12.1.0', 'Android12L', '15.0.0') to an API level."""
    s = v_str.strip().lower().replace(" ", "")
    if s in api_map:
        return api_map[s]

    # Normalize 'android-12.1.0_r12' or '12.1.0 (SD2A...)' -> '12.1' or '12l'
    if "12l" in s or re.search(r'(?:^|\D)12\.1(?:\D|$)', s):
        return api_map.get("12l", 32)

    m = re.search(r'(\d+)\.(\d+)', s)
    if m:
        major, minor = int(m.group(1)), int(m.group(2))
        if f"{major}.{minor}" in api_map:
            return api_map[f"{major}.{minor}"]
        if str(major) in api_map and minor == 0:
            return api_map[str(major)]
        if major >= 13:
            return major + 20
        if 10 <= major <= 12:
            return 32 if (major == 12 and minor >= 1) else major + 19

    m_maj = re.search(r'(\d+)', s)
    if m_maj:
        major = int(m_maj.group(1))
        if str(major) in api_map:
            return api_map[str(major)]
        if major >= 13:
            return major + 20
        if 10 <= major <= 12:
            return major + 19

    return None

# Cache reference pages once so checking multiple candidate devices is fast
_ref_cache = {
    "loaded": False,
    "api_map": {},
    "prefix_api_map": {},
    "build_patch_map": {},
    "table_html": "",
    "img_html": ""
}

def load_reference_pages():
    if _ref_cache["loaded"]:
        return
    _ref_cache["loaded"] = True
    api_map = _ref_cache["api_map"]
    prefix_api_map = _ref_cache["prefix_api_map"]
    build_patch_map = _ref_cache["build_patch_map"]

    try:
        req = urllib.request.Request(
            "https://source.android.com/docs/setup/reference/build-numbers",
            headers={'User-Agent': 'Mozilla/5.0'}
        )
        html = urllib.request.urlopen(req, timeout=15).read().decode('utf-8')

        for row in re.findall(r'<tr[^>]*>(.*?)</tr>', html, re.DOTALL | re.I):
            cols = [re.sub(r'<[^>]+>', '', c).strip() for c in re.findall(r'<td[^>]*>(.*?)</td>', row, re.DOTALL | re.I)]
            if len(cols) >= 2:
                m_api = re.search(r'API\s*level\s*(\d+)', " ".join(cols), re.I)
                if m_api:
                    api_val = int(m_api.group(1))
                    for col_text in cols[:2]:
                        if "api" in col_text.lower():
                            continue
                        key = col_text.lower().replace(" ", "")
                        api_map[key] = api_val
                        api_map[key.replace("android", "")] = api_val
                        for ver_tok in re.findall(r'\d+(?:\.\d+)?l?', key):
                            api_map[ver_tok] = api_val

        pos = html.find('id="source-code-tags-and-builds"')
        table_html = html[pos:] if pos != -1 else html
        end_pos = table_html.find('</table>')
        if end_pos != -1:
            table_html = table_html[:end_pos]
        _ref_cache["table_html"] = table_html

        # Learn build ID prefixes and exact security patch mappings from source-code-tags-and-builds
        for row in re.findall(r'<tr[^>]*>(.*?)</tr>', table_html, re.DOTALL | re.I):
            cols = [re.sub(r'<[^>]+>', '', c).strip() for c in re.findall(r'<td[^>]*>(.*?)</td>', row, re.DOTALL | re.I)]
            if len(cols) >= 3:
                build_id, tag_str, ver_str = cols[0], cols[1], cols[2]
                api = version_str_to_api(ver_str, api_map) or version_str_to_api(tag_str, api_map)
                m_bid = re.match(r'^([A-Z0-9]{3,4})\.(\d{6})', build_id, re.I)
                if api and m_bid:
                    p = m_bid.group(1).upper()
                    prefix_api_map[p] = api
                    prefix_api_map[p[:3]] = api

                # Extract security patch date (YYYY-MM-DD) if present in the row
                m_patch = re.search(r'(\d{4}-\d{2}-\d{2})', " ".join(cols))
                if m_patch and m_bid:
                    patch_date = m_patch.group(1)
                    build_patch_map[build_id.upper()] = patch_date
                    build_patch_map[f"{m_bid.group(1).upper()}.{m_bid.group(2)}"] = patch_date
    except Exception as e:
        print(f"Warning: Failed to fetch/parse source.android.com: {e}", file=sys.stderr)

    try:
        req = urllib.request.Request(
            "https://developers.google.com/android/images",
            headers={'User-Agent': 'Mozilla/5.0', 'Cookie': 'devsite_wall_acks=nexus-image-tos'}
        )
        img_html = urllib.request.urlopen(req, timeout=15).read().decode('utf-8')
        _ref_cache["img_html"] = img_html

        # Dynamically learn all (Version -> Build Prefix -> API) mappings across all factory images.
        # Beta builds (e.g. AP41, BP11, BP22) share their 3-char prefix (AP4, BP1, BP2) with stable (AP4A, BP1A, BP2A).
        for td_text in re.findall(r'<td>\s*([0-9][^<]*?\([A-Z0-9]+\.\d{6}[^<]*?\))\s*</td>', img_html, re.I):
            m_entry = re.search(r'^([^\(]+)\(\s*([A-Z0-9]{3,4})\.\d{6}', td_text.strip(), re.I)
            if m_entry:
                ver_part, bid_prefix = m_entry.group(1).strip(), m_entry.group(2).upper()
                api = version_str_to_api(ver_part, api_map)
                if api:
                    prefix_api_map[bid_prefix] = api
                    prefix_api_map[bid_prefix[:3]] = api
    except Exception as e:
        print(f"Warning: Failed to fetch/parse factory images page: {e}", file=sys.stderr)

def build_id_to_api(build_id):
    """Map a build ID (e.g. 'AP41.240726.009', 'AD1A.240530.030') to an API level dynamically."""
    prefix_api_map = _ref_cache["prefix_api_map"]
    m = re.match(r'^([A-Z0-9]{3,4})\.\d{6}', build_id.strip(), re.I)
    if not m:
        return None
    p = m.group(1).upper()
    if p in prefix_api_map:
        return prefix_api_map[p]
    if p[:3] in prefix_api_map:
        return prefix_api_map[p[:3]]
    return None

def resolve_security_patch(build_id):
    """
    Resolve VERSION.SECURITY_PATCH (YYYY-MM-05) from a build ID.
    1. Checks exact build ID match from source.android.com build-numbers table.
    2. Parses YYMMDD from the build ID:
       - If DD <= 10 (standard monthly release stamp, e.g. CP2A.260605.016), patch is YYYY-MM-05.
       - If DD > 10 (Canary/Beta mid-to-late month branch cutoff, e.g. ZP11.260918.007 -> 2026-10-05,
         ZP11.261016.008 -> 2026-11-05), patch rolls forward to the next month's 05.
    """
    load_reference_pages()
    bid_clean = build_id.strip().upper()
    build_patch_map = _ref_cache["build_patch_map"]

    if bid_clean in build_patch_map:
        return build_patch_map[bid_clean]

    m = re.search(r'(?:^|\b)([A-Z0-9]{3,4})\.(\d{2})(\d{2})(\d{2})\.\d+', bid_clean)
    if m:
        prefix, yy, mm, dd = m.group(1), int(m.group(2)), int(m.group(3)), int(m.group(4))
        short_key = f"{prefix}.{yy:02d}{mm:02d}{dd:02d}"
        if short_key in build_patch_map:
            return build_patch_map[short_key]

        year = 2000 + yy
        month = mm
        if 1 <= month <= 12:
            # Canary & Beta builds stamped after the 10th ship with the upcoming month's security patch
            if dd > 10:
                if month == 12:
                    year += 1
                    month = 1
                else:
                    month += 1
            return f"{year:04d}-{month:02d}-05"

    return existing_meta.get("VERSION.SECURITY_PATCH", "")

def api_to_release(api_val, api_map):
    """Map an API level (e.g. 37 or '37.2') to its numeric Android VERSION.RELEASE (e.g. '17')."""
    m = re.match(r'^(\d+)', str(api_val).strip())
    if not m:
        return None
    major_api = int(m.group(1))
    matches = [int(k) for k, v in api_map.items() if k.isdigit() and v == major_api and int(k) >= 9]
    if matches:
        return str(max(matches))
    if major_api >= 33:
        return str(major_api - 20)
    if 29 <= major_api <= 32:
        return "12" if major_api >= 31 else str(major_api - 19)
    return None

def read_remote_zip_entry(zip_url, match_fn, timeout=15):
    """Read a matching file entry from a remote ZIP archive using HTTP Range requests."""
    try:
        head_req = urllib.request.Request(zip_url, method="HEAD", headers={'User-Agent': 'Mozilla/5.0'})
        with urllib.request.urlopen(head_req, timeout=timeout) as resp:
            size = int(resp.headers['Content-Length'])

        tail_len = min(size, 65536)
        tail_start = size - tail_len
        tail_req = urllib.request.Request(
            zip_url,
            headers={'User-Agent': 'Mozilla/5.0', 'Range': f'bytes={tail_start}-{size - 1}'}
        )
        tail = urllib.request.urlopen(tail_req, timeout=timeout).read()

        eocd_pos = tail.rfind(b'PK\x05\x06')
        if eocd_pos == -1:
            return None
        cd_size, cd_offset = struct.unpack_from('<II', tail, eocd_pos + 12)

        # Handle ZIP64 EOCD if needed
        if cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF:
            loc_pos = tail.rfind(b'PK\x06\x07', 0, eocd_pos)
            if loc_pos == -1:
                return None
            z64_off = struct.unpack_from('<Q', tail, loc_pos + 8)[0]
            if z64_off >= tail_start:
                z64 = tail[z64_off - tail_start:]
            else:
                z64_req = urllib.request.Request(
                    zip_url,
                    headers={'User-Agent': 'Mozilla/5.0', 'Range': f'bytes={z64_off}-{z64_off + 55}'}
                )
                z64 = urllib.request.urlopen(z64_req, timeout=timeout).read()
            if not z64.startswith(b'PK\x06\x06'):
                return None
            cd_size, cd_offset = struct.unpack_from('<QQ', z64, 40)

        cd_req = urllib.request.Request(
            zip_url,
            headers={'User-Agent': 'Mozilla/5.0', 'Range': f'bytes={cd_offset}-{cd_offset + cd_size - 1}'}
        )
        cd = urllib.request.urlopen(cd_req, timeout=timeout).read()

        pos = 0
        while pos + 46 <= len(cd) and cd[pos:pos + 4] == b'PK\x01\x02':
            comp_method = struct.unpack_from('<H', cd, pos + 10)[0]
            comp_size, uncomp_size = struct.unpack_from('<II', cd, pos + 20)
            fname_len, extra_len, comment_len = struct.unpack_from('<HHH', cd, pos + 28)
            local_off = struct.unpack_from('<I', cd, pos + 42)[0]
            fname = cd[pos + 46:pos + 46 + fname_len].decode('utf-8', errors='replace')
            extra = cd[pos + 46 + fname_len:pos + 46 + fname_len + extra_len]
            pos += 46 + fname_len + extra_len + comment_len

            if not match_fn(fname):
                continue

            if comp_size == 0xFFFFFFFF or uncomp_size == 0xFFFFFFFF or local_off == 0xFFFFFFFF:
                ep = 0
                while ep + 4 <= len(extra):
                    hid, hsz = struct.unpack_from('<HH', extra, ep)
                    ep += 4
                    if hid == 0x0001:
                        zp = ep
                        if uncomp_size == 0xFFFFFFFF:
                            uncomp_size = struct.unpack_from('<Q', extra, zp)[0]
                            zp += 8
                        if comp_size == 0xFFFFFFFF:
                            comp_size = struct.unpack_from('<Q', extra, zp)[0]
                            zp += 8
                        if local_off == 0xFFFFFFFF:
                            local_off = struct.unpack_from('<Q', extra, zp)[0]
                        break
                    ep += hsz

            end_byte = min(size - 1, local_off + 30 + fname_len + 4096 + comp_size)
            entry_req = urllib.request.Request(
                zip_url,
                headers={'User-Agent': 'Mozilla/5.0', 'Range': f'bytes={local_off}-{end_byte}'}
            )
            chunk = urllib.request.urlopen(entry_req, timeout=timeout).read()
            l_fn_len, l_ex_len = struct.unpack_from('<HH', chunk, 26)
            data_start = 30 + l_fn_len + l_ex_len
            if data_start + comp_size > len(chunk):
                exact_start = local_off + data_start
                exact_req = urllib.request.Request(
                    zip_url,
                    headers={'User-Agent': 'Mozilla/5.0', 'Range': f'bytes={exact_start}-{exact_start + comp_size - 1}'}
                )
                data = urllib.request.urlopen(exact_req, timeout=timeout).read()
            else:
                data = chunk[data_start:data_start + comp_size]
            if comp_method == 8:
                data = zlib.decompress(data, -15)
            return data.decode('utf-8', errors='replace')
    except Exception as e:
        print(f"Warning: Failed to read ZIP entry from {zip_url}: {e}", file=sys.stderr)
    return None

def parse_kv_text(text):
    props = {}
    if not text:
        return props
    for line in text.splitlines():
        if '=' in line and not line.startswith('#'):
            k, v = line.split('=', 1)
            props[k.strip()] = v.strip()
    return props

def read_remote_zip_build_prop(zip_url, timeout=15):
    """Read build.prop from a remote Android SDK system image ZIP using HTTP Range requests."""
    text = read_remote_zip_entry(
        zip_url,
        lambda fname: fname.endswith('/build.prop') or fname == 'build.prop',
        timeout=timeout
    )
    return parse_kv_text(text)

def read_remote_zip_ota_metadata(zip_url, timeout=15):
    """Read META-INF/com/android/metadata from a remote Pixel OTA ZIP using HTTP Range requests."""
    text = read_remote_zip_entry(
        zip_url,
        lambda fname: fname == 'META-INF/com/android/metadata',
        timeout=timeout
    )
    return parse_kv_text(text)

def fetch_ota_metadata(product, build_id, build_node):
    """Fetch official Pixel OTA metadata for non-Canary Beta/QPR builds from developer.android.com."""
    pm = (build_node or {}).get("previewMetadata") or {}
    track = str(pm.get("releaseTrackName", ""))
    pages = []
    m = re.search(r'Android\s+(\d+)(?:\s+QPR\s*(\d+))?', track, re.I)
    if m:
        ver, qpr = m.group(1), m.group(2)
        if qpr:
            pages.append(f"https://developer.android.com/about/versions/{ver}/qpr{qpr}/download-ota")
        else:
            pages.append(f"https://developer.android.com/about/versions/{ver}/download-ota")
    latest_ota = f"https://developer.android.com/about/versions/{latest_version}/download-ota"
    if latest_ota not in pages:
        pages.append(latest_ota)

    bid_lower = build_id.strip().lower()
    prod_lower = product.strip().lower()
    for page_url in pages:
        try:
            req = urllib.request.Request(page_url, headers={'User-Agent': 'Mozilla/5.0'})
            html = urllib.request.urlopen(req, timeout=15).read().decode('utf-8')
        except Exception:
            continue

        zips = re.findall(r'https://dl\.google\.com/[^"\'\s<>]+\.zip', html)
        exact_matches = [z for z in zips if f"/{prod_lower}-ota-{bid_lower}" in z.lower()]
        any_matches = [z for z in zips if f"-ota-{bid_lower}" in z.lower()]
        for zip_url in (exact_matches[:1] or any_matches[:1]):
            meta = read_remote_zip_ota_metadata(zip_url)
            if meta.get("post-build"):
                return meta
    return {}

def resolve_sdk_sysimg_props(build_id, is_canary=True):
    """
    Inspect Google's official Android SDK system image manifest and build.prop (via HTTP Range)
    to retrieve exact ro.build.version.release, ro.build.version.codename, and security patch.
    """
    bid_clean = build_id.strip().upper()
    m_stem = re.match(r'^([A-Z0-9]{3,4}\.\d{6})', bid_clean)
    bid_stem = m_stem.group(1) if m_stem else bid_clean

    manifest_bases = [
        "https://dl.google.com/android/repository/sys-img/google_apis_playstore/",
        "https://dl.google.com/android/repository/sys-img/google_apis/",
    ]
    for base_url in manifest_bases:
        try:
            req = urllib.request.Request(
                base_url + "sys-img2-3.xml",
                headers={'User-Agent': 'Mozilla/5.0'}
            )
            xml = urllib.request.urlopen(req, timeout=15).read().decode('utf-8')
        except Exception as e:
            print(f"Warning: Failed to fetch {base_url}sys-img2-3.xml: {e}", file=sys.stderr)
            continue

        candidates = []
        for pkg in re.findall(r'<remotePackage[^>]*>.*?</remotePackage>', xml, re.S):
            m_path = re.search(r'path="([^"]+)"', pkg)
            m_api = re.search(r'<api-level>([^<]+)</api-level>', pkg)
            m_url = re.search(r'<url>([^<]+)</url>', pkg)
            if not m_path or not m_api or not m_url:
                continue
            path = m_path.group(1)
            path_lower = path.lower()
            if is_canary:
                if 'canary' not in path_lower:
                    continue
                m_date = re.search(r'android-canary-(\d{8})', path_lower)
                sort_key = (int(m_date.group(1)) if m_date else 0, 0)
            else:
                if 'beta' not in path_lower:
                    continue
                m_ver = re.search(r'android-(\d+)(?:\.(\d+))?-beta(\d+)', path_lower)
                sort_key = (
                    int(m_ver.group(1)) * 100 + int(m_ver.group(2) or 0) if m_ver else 0,
                    int(m_ver.group(3)) if m_ver else 0
                )
            abi_prio = 1 if 'arm64' in path_lower else 0
            candidates.append((sort_key, abi_prio, m_api.group(1).strip(), base_url + m_url.group(1).strip()))

        if not candidates:
            continue

        candidates.sort(key=lambda x: (x[0], x[1]), reverse=True)
        seen_keys = set()
        unique_candidates = []
        for cand in candidates:
            if cand[0] not in seen_keys:
                seen_keys.add(cand[0])
                unique_candidates.append(cand)

        fallback_props = None
        fallback_xml_api = None
        for _, _, xml_api, zip_url in unique_candidates[:3]:
            if fallback_xml_api is None:
                fallback_xml_api = xml_api
            props = read_remote_zip_build_prop(zip_url)
            if not props:
                continue
            if fallback_props is None:
                fallback_props = props
            prop_bid = props.get("ro.build.id", "").strip().upper()
            if prop_bid == bid_clean or (bid_stem and prop_bid.startswith(bid_stem)):
                return props, xml_api, True

        if is_canary and (fallback_props or fallback_xml_api):
            return fallback_props or {}, fallback_xml_api, False

    return {}, None, False

def resolve_build_metadata(product, device, build_id, build_inc, build_node=None, is_canary=False):
    """
    Resolve exact (fingerprint, VERSION.RELEASE, VERSION.SECURITY_PATCH) for the selected build:
    1. For non-Canary builds, reads Google's signed Pixel OTA META-INF/com/android/metadata
       (via HTTP Range) to obtain the exact post-build fingerprint, SDK level, and security patch.
    2. Inspects Android SDK system image build.prop (via HTTP Range) for Canary/Beta builds.
    3. Falls back to source.android.com, factory images, and releaseTrackName metadata.
    """
    load_reference_pages()
    api_map = _ref_cache["api_map"]
    img_html = _ref_cache["img_html"]
    bid_clean = build_id.strip().upper()
    pm = (build_node or {}).get("previewMetadata") or {}
    track = str(pm.get("releaseTrackName", ""))

    fp_rel = None
    release = None
    security_patch = None

    # 1. Authoritative Pixel OTA metadata (non-Canary Beta/QPR builds)
    if not is_canary:
        ota_meta = fetch_ota_metadata(product, build_id, build_node)
        post_build = ota_meta.get("post-build", "").strip()
        if post_build:
            m_fp = re.match(r'^[^/]+/[^/]+/[^:]+:([^/]+)/([^/]+)/([^:]+):', post_build)
            if m_fp:
                fp_rel = m_fp.group(1)
        post_sdk = ota_meta.get("post-sdk-level", "").strip()
        if post_sdk:
            release = api_to_release(post_sdk, api_map)
        elif fp_rel and fp_rel.isdigit():
            release = fp_rel
        ota_patch = ota_meta.get("post-security-patch-level", "").strip()
        if re.match(r'^\d{4}-\d{2}-\d{2}$', ota_patch):
            security_patch = ota_patch

    # 2. Android SDK system image build.prop (Canary builds, or fallback for Beta)
    if not (fp_rel and release and security_patch):
        props, xml_api, exact_match = resolve_sdk_sysimg_props(build_id, is_canary=is_canary)
        prop_rel = props.get("ro.build.version.release", "").strip()
        prop_code = props.get("ro.build.version.codename", "").strip()
        prop_patch = props.get("ro.build.version.security_patch", "").strip()

        if not release:
            if prop_rel.isdigit():
                release = prop_rel
            elif xml_api:
                release = api_to_release(xml_api, api_map)
        if not fp_rel:
            if is_canary:
                fp_rel = "CANARY"
            elif exact_match and prop_code:
                fp_rel = release if prop_code.upper() == "REL" else prop_code
        if not security_patch and exact_match and re.match(r'^\d{4}-\d{2}-\d{2}$', prop_patch):
            security_patch = prop_patch

    # 3. Fallbacks for release version
    if not release:
        m_qpr = re.search(r'Android\s+(\d+)\s+QPR', track, re.I)
        if m_qpr:
            release = m_qpr.group(1)
    if not release and not is_canary:
        api = build_id_to_api(bid_clean)
        if api:
            release = api_to_release(api, api_map)
    if not release and api_map:
        release = api_to_release(max(api_map.values()), api_map)
    if not release and img_html:
        stable_vers = [int(v) for v in re.findall(r'<td>\s*(\d+)\.\d+\.\d+\s*\([A-Z0-9]+\.\d{6}', img_html, re.I)]
        if stable_vers:
            release = str(max(stable_vers))
    if not release:
        release = latest_version

    # 4. Fallbacks for fingerprint release/codename segment
    if not fp_rel:
        if is_canary:
            fp_rel = "CANARY"
        else:
            m_track = re.search(r'Android\s+(\d+)(?:\s+QPR)?', track, re.I)
            if m_track and "qpr" not in track.lower() and release.isdigit() and int(m_track.group(1)) > int(release):
                fp_rel = "DEV"
            else:
                fp_rel = release

    # 5. Fallback for security patch
    if not security_patch:
        security_patch = resolve_security_patch(build_id)

    fingerprint = f"google/{product}/{device}:{fp_rel}/{build_id}/{build_inc}:user/release-keys"
    return fingerprint, release, security_patch

def select_primary_initial_sdk(api_counts):
    """
    Given a Counter({api_level: build_count}), filter out brief pre-release factory
    stopgaps (e.g. caiman shipping with 2 AD1A Android 14 builds in Aug-Sep 2024
    right before its full Android 15 generation cycle).
    """
    if not api_counts:
        return None
    sorted_apis = sorted(api_counts.keys())
    if len(sorted_apis) >= 2:
        first_api, second_api = sorted_apis[0], sorted_apis[1]
        # If the earliest API only had 1-2 stopgap builds while the next API had a full cycle (>= 3)
        if api_counts[first_api] < 3 and api_counts[second_api] >= 3:
            return second_api
    return sorted_apis[0]

def find_initial_sdk(device_name, codename, flash_key):
    load_reference_pages()
    clean_code = codename.lower().replace("_beta", "").strip()
    target_norm = re.sub(r'\s+', ' ', device_name.lower().replace('google', '')).strip()
    api_map = _ref_cache["api_map"]
    table_html = _ref_cache["table_html"]
    img_html = _ref_cache["img_html"]

    # 1. Check official Factory Images page scoped strictly to this codename's build rows
    if img_html:
        pattern = rf'<tr\s+id="{re.escape(clean_code)}(?:[a-z0-9]+\.\d+)[^"]*"[^>]*>\s*<td>([^<]+)</td>'
        ver_matches = re.findall(pattern, img_html, re.I)
        if ver_matches:
            img_counts = Counter()
            for v_str in ver_matches:
                api = version_str_to_api(v_str, api_map)
                if api:
                    img_counts[api] += 1
            sdk = select_primary_initial_sdk(img_counts)
            if sdk:
                return sdk

    # 2. Check Android Flash Station (_beta track first, then production) via dynamic build ID decoding
    if flash_key:
        for query_prod in (f"{clean_code}_beta", clean_code):
            try:
                station_req = urllib.request.Request(
                    f"https://content-flashstation-pa.googleapis.com/v1/builds?product={query_prod}&key={flash_key}",
                    headers={'Referer': 'https://flash.android.com/'}
                )
                data = json.loads(urllib.request.urlopen(station_req, timeout=10).read().decode('utf-8'))
                builds = data.get("flashstationBuild", [])
                fs_counts = Counter()
                for b in builds:
                    rc_name = str(b.get("releaseCandidateName", ""))
                    api = build_id_to_api(rc_name)
                    if api and api >= 21:
                        fs_counts[api] += 1
                if fs_counts:
                    return min(fs_counts.keys()) if query_prod.endswith("_beta") else select_primary_initial_sdk(fs_counts)
            except Exception as e:
                print(f"Warning: Failed to fetch flash station builds for {query_prod}: {e}", file=sys.stderr)

    # 3. Fallback to Source Code Tags and Builds table
    if table_html:
        tag_counts = Counter()
        for row in re.findall(r'<tr[^>]*>(.*?)</tr>', table_html, re.DOTALL | re.I):
            cols = [re.sub(r'<[^>]+>', '', c).strip() for c in re.findall(r'<td[^>]*>(.*?)</td>', row, re.DOTALL | re.I)]
            if len(cols) >= 4:
                tag_str, ver_str, dev_col = cols[1], cols[2], cols[3]
                api = version_str_to_api(ver_str, api_map) or version_str_to_api(tag_str, api_map)
                if not api:
                    continue
                for dev in dev_col.split(','):
                    dev_norm = re.sub(r'\s+', ' ', dev.lower().replace('google', '')).strip()
                    if dev_norm == target_norm:
                        tag_counts[api] += 1
        sdk = select_primary_initial_sdk(tag_counts)
        if sdk:
            return sdk

    return None

devices = {}
for m in re.finditer(r'<tr\s+id="([^"]+)"[^>]*>\s*<td>([^<]+)</td>', factory_html, re.I):
    codename = m.group(1).strip()
    name = m.group(2).strip()
    devices[name] = codename + "_beta"

if not devices:
    print("Could not find any devices in the latest factory images.")
    sys.exit(1)

print("Getting flash station key...")
flash_html = get_html("https://flash.android.com/")
flash_key_match = re.search(r'data-client-config\s*=\s*"(?:[^,]*?,){2}\s*&quot;([^&]+)&quot;', flash_html, re.I)
if not flash_key_match:
    print("Failed to get flash key.")
    sys.exit(1)

flash_key = flash_key_match.group(1).replace("&quot;", '"').replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")

def collect_builds(node, acc):
    if isinstance(node, dict):
        if "releaseCandidateName" in node and "buildId" in node:
            acc.append((str(node["releaseCandidateName"]), str(node["buildId"]), node))
        for v in node.values():
            collect_builds(v, acc)
    elif isinstance(node, list):
        for v in node:
            collect_builds(v, acc)

def parse_build_inc(val):
    s = str(val).strip()
    return int(s) if s.isdigit() else -1

def is_target_build_or_newer(rc_name, build_inc):
    if rc_name.strip().upper() == MIN_BUILD_ID.upper():
        return True
    return parse_build_inc(build_inc) >= MIN_BUILD_INCREMENTAL

def is_canary_build(rc_name, node):
    pm = (node or {}).get("previewMetadata") or {}
    if isinstance(pm.get("canary"), bool):
        return pm["canary"]
    url = str((node or {}).get("factoryImageDownloadUrl", "")).lower()
    if "/canary/" in url:
        return True
    return rc_name.strip().upper().startswith("ZP")

def select_newest_target_build(station_json):
    """
    Pick the newest active build (highest numeric buildId / incremental) across all
    tracks (Beta, QPR Beta, Canary) that meets MIN_BUILD_ID / MIN_BUILD_INCREMENTAL.
    """
    builds = []
    try:
        collect_builds(json.loads(station_json), builds)
    except ValueError:
        for rc, bi in zip(re.finditer(r'"releaseCandidateName"\s*:\s*"([^"]+)"', station_json),
                          re.finditer(r'"buildId"\s*:\s*"([^"]+)"', station_json)):
            builds.append((rc.group(1), bi.group(1), {}))

    if not builds:
        return None

    active_builds = [b for b in builds if (b[2].get("previewMetadata") or {}).get("active") is True]
    pool = active_builds if active_builds else builds

    qualifying = [b for b in pool if is_target_build_or_newer(b[0], b[1])]
    if not qualifying and active_builds:
        qualifying = [b for b in builds if is_target_build_or_newer(b[0], b[1])]
    if not qualifying:
        return None

    pick = max(qualifying, key=lambda b: (parse_build_inc(b[1]), b[0].upper()))
    return pick[0], pick[1], pick[2], is_canary_build(pick[0], pick[2])

candidate_names = list(devices.keys())
random.shuffle(candidate_names)

device_name = None
product = None
device = None
initial_sdk = None
build_id = None
build_inc = None
build_node = None
is_canary = False

for cand_name in candidate_names:
    cand_product = devices[cand_name]
    cand_device = cand_product.replace("_beta", "")
    print(f"Checking initial SDK for {cand_name} ({cand_device})...")
    sdk = find_initial_sdk(cand_name, cand_device, flash_key)
    if sdk is None or sdk < MIN_INITIAL_SDK:
        print(f"Skipping {cand_name} ({cand_device}): initial SDK {sdk} is less than {MIN_INITIAL_SDK}.")
        continue

    print(f"Fetching build information for {cand_name} ({cand_product})...")
    try:
        station_req = urllib.request.Request(
            f"https://content-flashstation-pa.googleapis.com/v1/builds?product={cand_product}&key={flash_key}",
            headers={'Referer': 'https://flash.android.com/'}
        )
        station_json = urllib.request.urlopen(station_req, timeout=10).read().decode('utf-8')
    except Exception as e:
        print(f"Skipping {cand_name} ({cand_product}): failed to fetch builds: {e}", file=sys.stderr)
        continue

    picked = select_newest_target_build(station_json)
    if not picked:
        print(f"Skipping {cand_name} ({cand_product}): no build >= {MIN_BUILD_ID} ({MIN_BUILD_INCREMENTAL}) found.")
        continue

    device_name = cand_name
    product = cand_product
    device = cand_device
    initial_sdk = sdk
    build_id, build_inc, build_node, is_canary = picked
    break

if not device_name or not build_id or not build_inc:
    print(f"Could not find any device with DEVICE_INITIAL_SDK_INT >= {MIN_INITIAL_SDK} and build >= {MIN_BUILD_ID} ({MIN_BUILD_INCREMENTAL}).")
    sys.exit(1)

print(f"Selected random device: {device_name} ({device}), initial SDK {initial_sdk}")

fingerprint, RELEASE, security_patch = resolve_build_metadata(
    product, device, build_id, build_inc, build_node=build_node, is_canary=is_canary
)
if not security_patch:
    print(f"Could not resolve security patch for build ID: {build_id}")
    sys.exit(1)

print(f"Resolved build {build_id} ({build_inc}) -> Android {RELEASE}, security patch {security_patch}")

existing_meta["MANUFACTURER"] = "Google"
existing_meta["MODEL"] = device_name
existing_meta["FINGERPRINT"] = fingerprint
existing_meta["BRAND"] = "google"
existing_meta["PRODUCT"] = product
existing_meta["DEVICE"] = device
existing_meta["ID"] = build_id
existing_meta["VERSION.INCREMENTAL"] = build_inc
existing_meta["VERSION.RELEASE"] = RELEASE
existing_meta["VERSION.SECURITY_PATCH"] = security_patch
existing_meta["VERSION.DEVICE_INITIAL_SDK_INT"] = str(initial_sdk)
existing_meta["TYPE"] = "user"
existing_meta["TAGS"] = "release-keys"

with open(out_file, "w") as f:
    json.dump(existing_meta, f, indent=4)

xml_file = "CertifiedPropsOverlay/res/values/config.xml"
os.makedirs(os.path.dirname(xml_file), exist_ok=True)
items_xml = "\n".join([f"        <item>{k}:{v}</item>" for k, v in existing_meta.items()])
xml_content = f"""<?xml version="1.0" encoding="utf-8"?>
<!--
     Copyright (C) 2023 Paranoid Android
     SPDX-License-Identifier: Apache-2.0
-->
<resources>
    <!-- Build properties from a GMS certified device -->
    <string-array name="config_certifiedBuildProperties" translatable="false">
{items_xml}
    </string-array>
</resources>
"""

with open(xml_file, "w") as f:
    f.write(xml_content)

print(f"\nSuccessfully generated random PIF and updated files:\n- {os.path.abspath(out_file)}\n- {os.path.abspath(xml_file)}")
print("\nNew injected mock configurations:")
print(json.dumps(existing_meta, indent=4))
EOF
