#!/usr/bin/env python3
"""Generate latest.json and Sparkle appcast.xml for a FocusMyTime release."""

import argparse
import datetime
import email.utils
import hashlib
import json
import os
import xml.sax.saxutils as saxutils

MIRROR_BASE_URL = "https://focus.dluserver.cn/downloads"


def compute_sha256(file_path):
    digest = hashlib.sha256()
    with open(file_path, "rb") as file_obj:
        while True:
            chunk = file_obj.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def build_asset_entry(assets_dir, filename, github_base_url, mirror_base_url):
    full_path = os.path.join(assets_dir, filename)
    if not os.path.isfile(full_path):
        return None
    return {
        "name": filename,
        "url": f"{github_base_url}/{filename}",
        "mirrorUrl": f"{mirror_base_url}/{filename}",
        "size": os.path.getsize(full_path),
        "sha256": compute_sha256(full_path),
    }


def read_text_if_exists(file_path):
    if not file_path or not os.path.isfile(file_path):
        return ""
    with open(file_path, "r", encoding="utf-8") as file_obj:
        return file_obj.read().strip()


def write_appcast(
    output_path,
    version,
    build_number,
    tag,
    release_notes,
    html_url,
    pub_date_rfc822,
    macos_entry,
    ed_signature,
):
    safe_notes = saxutils.escape(release_notes)
    safe_title = saxutils.escape(f"FocusMyTime {tag}")
    safe_link = saxutils.escape(html_url)
    safe_url = saxutils.escape(macos_entry["url"])
    safe_sig = saxutils.escape(ed_signature)
    length = macos_entry["size"]

    xml_content = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>FocusMyTime Updates</title>
    <link>{safe_link}</link>
    <description>FocusMyTime macOS 自动更新清单</description>
    <language>zh-CN</language>
    <item>
      <title>{safe_title}</title>
      <pubDate>{pub_date_rfc822}</pubDate>
      <link>{safe_link}</link>
      <sparkle:version>{build_number}</sparkle:version>
      <sparkle:shortVersionString>{saxutils.escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<pre style="white-space:pre-wrap;font-family:-apple-system,sans-serif;">{safe_notes}</pre>]]></description>
      <enclosure url="{safe_url}" length="{length}" type="application/octet-stream" sparkle:edSignature="{safe_sig}" />
    </item>
  </channel>
</rss>
"""
    with open(output_path, "w", encoding="utf-8") as file_obj:
        file_obj.write(xml_content)


def main():
    parser = argparse.ArgumentParser(description="Generate FocusMyTime update manifests")
    parser.add_argument("--tag", required=True, help="Release tag, e.g. v1.13.1")
    parser.add_argument("--version", required=True, help="Version without v, e.g. 1.13.1")
    parser.add_argument("--build-number", required=True, type=int, help="Numeric build number")
    parser.add_argument("--repo", required=True, help="GitHub repo owner/name")
    parser.add_argument("--assets-dir", required=True, help="Directory holding release assets")
    parser.add_argument("--release-notes", required=True, help="Path to release_notes.md")
    parser.add_argument("--sparkle-sig-file", default="", help="Optional path containing Sparkle EdDSA signature")
    parser.add_argument("--mirror-base-url", default=MIRROR_BASE_URL, help="Fallback mirror base URL")
    parser.add_argument("--out-dir", required=True, help="Output directory for latest.json and appcast.xml")
    args = parser.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    github_base_url = f"https://github.com/{args.repo}/releases/download/{args.tag}"
    html_url = f"https://github.com/{args.repo}/releases/tag/{args.tag}"
    release_notes = read_text_if_exists(args.release_notes) or "暂无更新说明"
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    published_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    pub_date_rfc822 = email.utils.format_datetime(now_utc)

    assets = {}

    macos_zip_name = f"FocusMyTime-macOS-x64-{args.tag}.zip"
    macos_dmg_name = f"FocusMyTime-macOS-x64-{args.tag}.dmg"
    macos_entry = build_asset_entry(args.assets_dir, macos_zip_name, github_base_url, args.mirror_base_url)
    macos_dmg_entry = build_asset_entry(args.assets_dir, macos_dmg_name, github_base_url, args.mirror_base_url)
    ed_signature = read_text_if_exists(args.sparkle_sig_file)

    if macos_entry is not None:
        if ed_signature:
            macos_entry["edSignature"] = ed_signature
        if macos_dmg_entry is not None:
            macos_entry["dmgUrl"] = macos_dmg_entry["url"]
            macos_entry["dmgMirrorUrl"] = macos_dmg_entry["mirrorUrl"]
        assets["macos"] = macos_entry
    elif macos_dmg_entry is not None:
        assets["macos"] = macos_dmg_entry

    windows_name = f"FocusMyTime-Windows-Setup-{args.tag}.exe"
    windows_entry = build_asset_entry(args.assets_dir, windows_name, github_base_url, args.mirror_base_url)
    if windows_entry is not None:
        assets["windows"] = windows_entry

    android_name = f"FocusMyTime-Android-{args.tag}.apk"
    android_entry = build_asset_entry(args.assets_dir, android_name, github_base_url, args.mirror_base_url)
    if android_entry is not None:
        assets["android"] = android_entry

    manifest = {
        "version": args.version,
        "buildNumber": args.build_number,
        "tag": args.tag,
        "releaseNotes": release_notes,
        "htmlUrl": html_url,
        "publishedAt": published_iso,
        "assets": assets,
    }

    latest_json_path = os.path.join(args.out_dir, "latest.json")
    with open(latest_json_path, "w", encoding="utf-8") as file_obj:
        json.dump(manifest, file_obj, ensure_ascii=False, indent=2)
        file_obj.write("\n")
    print(f"Wrote {latest_json_path}")

    if macos_entry is not None and ed_signature:
        appcast_path = os.path.join(args.out_dir, "appcast.xml")
        write_appcast(
            output_path=appcast_path,
            version=args.version,
            build_number=args.build_number,
            tag=args.tag,
            release_notes=release_notes,
            html_url=html_url,
            pub_date_rfc822=pub_date_rfc822,
            macos_entry=macos_entry,
            ed_signature=ed_signature,
        )
        print(f"Wrote {appcast_path}")
    else:
        print("Skipping appcast.xml (macOS zip or Sparkle EdDSA signature missing).")


if __name__ == "__main__":
    main()
