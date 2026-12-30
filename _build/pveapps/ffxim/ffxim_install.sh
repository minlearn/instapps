###############

silent() { "$@" >/dev/null 2>&1 || { echo "Error running: $*"; echo "sth error"; exit 1; }; }


debmirror=${1:-http://archive.debian.org/debian}
echo -e "deb ${debmirror} bullseye main\ndeb ${debmirror} bullseye-updates main" > /etc/apt/sources.list # \ndeb ${debmirror}-security bullseye-security main

echo "Installing Dependencies"
silent apt-get update -y
silent apt-get install -y curl sudo mc wget unzip gnupg
echo "Installed Dependencies"

cd /root

rlsmirror=${2:-https://github.com/minlearn/instapps/releases/download/inital}
mkdir -p download
wget --no-check-certificate $rlsmirror/ffxim.tar.xz -O download/xim.tar.xz

cat > download/convert_ffxi_audio.py << 'EOLL'
#!/usr/bin/env python3
"""
FFXI Audio Converter
Converts .bgw and .spw files to .ogg format using vgmstream-cli and ffmpeg

Usage: python3 convert_ffxi_audio.py /path/to/sound/folder
"""

from __future__ import annotations

import os
import re
import sys
import subprocess
import wave
from pathlib import Path
from typing import List, Optional, Tuple


def parse_loop_info(output: str) -> Tuple[Optional[int], Optional[int]]:
    """Extract loop start sample and total sample count from vgmstream meta output."""
    loop_start = None
    total_samples = None

    for pattern in (
        r'(?i)loop\s*_?start\s*(?:sample)?\s*:?\s*(\d+)',
        r'(?i)loop\s*start\s*(?:sample)?\s*=\s*(\d+)',
    ):
        m = re.search(pattern, output)
        if m:
            loop_start = int(m.group(1))
            break

    for pattern in (
        r'(?i)(?:num|total|stream\s+total)\s*_?\s*samples?\s*:?\s*(\d+)',
        r'(?i)(?:num|total|stream\s+total)\s*_?\s*samples?\s*=?\s*(\d+)',
    ):
        m = re.search(pattern, output)
        if m:
            total_samples = int(m.group(1))
            break

    return loop_start, total_samples


def wav_total_samples(path: Path) -> Optional[int]:
    """Read the total sample count directly from a wav file."""
    try:
        with wave.open(str(path), 'rb') as w:
            return w.getnframes()
    except Exception:
        return None


def find_audio_files(folder: Path) -> List[Path]:
    """Recursively find all .bgw and .spw files"""
    files = []
    for ext in ('*.bgw', '*.spw', '*.BGW', '*.SPW'):
        files.extend(folder.rglob(ext))
    return sorted(files)


def convert_file(input_path: Path, vgmstream_cmd: str = 'vgmstream-cli', force: bool = False) -> bool:
    """
    Convert a single .bgw/.spw file to .ogg
    Returns True if successful, False otherwise
    """
    # Build output paths
    wav_path = input_path.with_suffix('.wav')
    ogg_path = input_path.with_suffix('.ogg')
    
    # Skip if .ogg already exists
    if ogg_path.exists() and not force:
        print(f"  [SKIP] {ogg_path.name} already exists")
        return True
    
    try:
        # Step 1: Convert to WAV using vgmstream-cli
        result = subprocess.run(
            [vgmstream_cmd, '-o', str(wav_path), str(input_path)],
            capture_output=True,
            text=True
        )
        
        if result.returncode != 0 or not wav_path.exists():
            print(f"  [FAIL] vgmstream failed: {result.stderr.strip()}")
            return False
        
        # Step 2: Convert WAV to OGG using ffmpeg (embedding loop metadata)
        meta = subprocess.run(
            [vgmstream_cmd, '-m', str(input_path)],
            capture_output=True,
            text=True
        )
        loop_start, total_samples = parse_loop_info(meta.stdout + meta.stderr)

        if total_samples is None:
            total_samples = wav_total_samples(wav_path)
        if loop_start is None:
            loop_start = 0
        if total_samples is None or total_samples < 0:
            total_samples = 0
        if loop_start < 0:
            loop_start = 0

        # Always embed SAMPLES + LOOPSTART so the OGG has exactly 3 vorbis tags
        # (ENCODER + SAMPLES + LOOPSTART), which the engine strictly requires.
        ffmpeg_cmd = ['ffmpeg', '-i', str(wav_path), '-c:a', 'libvorbis', '-q:a', '4']
        ffmpeg_cmd += ['-metadata', f'SAMPLES={total_samples}', '-metadata', f'LOOPSTART={loop_start}']
        ffmpeg_cmd += [str(ogg_path), '-y', '-loglevel', 'error']

        result = subprocess.run(
            ffmpeg_cmd,
            capture_output=True,
            text=True
        )
        
        if result.returncode != 0 or not ogg_path.exists():
            print(f"  [FAIL] ffmpeg failed: {result.stderr.strip()}")
            # Clean up wav if ffmpeg failed
            if wav_path.exists():
                wav_path.unlink()
            return False
        
        # Step 3: Delete intermediate WAV file
        wav_path.unlink()
        
        print(f"  [OK] {ogg_path.name}")
        return True
        
    except FileNotFoundError as e:
        print(f"  [ERROR] Command not found: {e.filename}")
        return False
    except Exception as e:
        print(f"  [ERROR] {e}")
        # Clean up any leftover files
        if wav_path.exists():
            wav_path.unlink()
        return False


def main():
    force = '--force' in sys.argv
    positional = [a for a in sys.argv[1:] if a != '--force']

    if len(positional) < 1:
        print("FFXI Audio Converter")
        print("====================")
        print()
        print("Converts .bgw and .spw files to .ogg format")
        print()
        print(f"Usage: {sys.argv[0]} <sound_folder> [vgmstream_path] [--force]")
        print("Download from: https://github.com/vgmstream/vgmstream/releases")
        print()
        print("Arguments:")
        print("  sound_folder    - Path to FFXI sound folder")
        print("  vgmstream_path  - Optional path to vgmstream-cli (default: vgmstream-cli)")
        print("  --force         - Re-convert tracks that already have an .ogg output")
        print()
        print("Example:")
        print(f"  {sys.argv[0]} '/home/user/FINAL FANTASY XI/sound'")
        print(f"  {sys.argv[0]} '/home/user/FINAL FANTASY XI/sound' ./vgmstream-cli")
        sys.exit(1)
    
    sound_folder = Path(positional[0])
    vgmstream_cmd = positional[1] if len(positional) > 1 else 'vgmstream-cli'
    
    # Validate folder
    if not sound_folder.exists():
        print(f"Error: Folder not found: {sound_folder}")
        sys.exit(1)
    
    if not sound_folder.is_dir():
        print(f"Error: Not a directory: {sound_folder}")
        sys.exit(1)
    
    # Check dependencies
    print("Checking dependencies...")
    
    try:
        subprocess.run([vgmstream_cmd], capture_output=True)
        print(f"  vgmstream-cli: OK ({vgmstream_cmd})")
    except FileNotFoundError:
        print(f"  vgmstream-cli: NOT FOUND")
        print()
        print("Download from: https://github.com/vgmstream/vgmstream/releases")
        print("  - Download vgmstream-linux-cli.tar.gz")
        print("  - Extract and provide path as second argument")
        sys.exit(1)
    
    try:
        subprocess.run(['ffmpeg', '-version'], capture_output=True)
        print("  ffmpeg: OK")
    except FileNotFoundError:
        print("  ffmpeg: NOT FOUND")
        print()
        print("Install with: sudo apt install ffmpeg")
        sys.exit(1)
    
    print()
    
    # Find all audio files
    print(f"Scanning: {sound_folder}")
    audio_files = find_audio_files(sound_folder)
    
    bgw_count = sum(1 for f in audio_files if f.suffix.lower() == '.bgw')
    spw_count = sum(1 for f in audio_files if f.suffix.lower() == '.spw')
    
    print(f"  Found {bgw_count} .bgw files (music)")
    print(f"  Found {spw_count} .spw files (sound effects)")
    print(f"  Total: {len(audio_files)} files")
    print()
    
    if not audio_files:
        print("No files to convert.")
        sys.exit(0)
    
    # Process files
    print("Converting...")
    print("=" * 50)
    
    converted = 0
    skipped = 0
    failed = 0
    
    for i, input_path in enumerate(audio_files, 1):
        rel_path = input_path.relative_to(sound_folder)
        print(f"[{i}/{len(audio_files)}] {rel_path}")
        
        ogg_path = input_path.with_suffix('.ogg')
        if ogg_path.exists() and not force:
            skipped += 1
            print(f"  [SKIP] Already exists")
            continue
        
        if convert_file(input_path, vgmstream_cmd, force):
            converted += 1
        else:
            failed += 1
    
    # Summary
    print()
    print("=" * 50)
    print("Complete!")
    print(f"  Converted: {converted}")
    print(f"  Skipped:   {skipped}")
    print(f"  Failed:    {failed}")


if __name__ == '__main__':
    main()
EOLL

FFXI_DIR=/var/www/html

silent apt-get install -y nginx msitools ffmpeg python3
if [ ! -x "/usr/local/bin/unrar" ]; then
    echo "Fetching RARLAB unrar 7.10 (Debian's unrar 6.x cannot read this archive)..."
    curl -fsSL --retry 3 --retry-delay 2 -o "/tmp/unrar.tgz" \
        "https://www.rarlab.com/rar/rarlinux-x64-710.tar.gz" || {
        echo "ERROR: failed to fetch RARLAB unrar" >&2
        return 1
    }
    tar -xzf "/tmp/unrar.tgz" -C "/usr/local/bin" --strip-components=1 rar/unrar || {
        echo "ERROR: failed to unpack RARLAB unrar" >&2
        return 1
    }
    chmod +x "/usr/local/bin/unrar"
    rm -f "/tmp/unrar.tgz"
fi
if [ ! -x "/usr/local/bin/vgmstream-cli" ]; then
    echo "Fetching vgmstream-cli..."
    curl -fsSL --retry 3 --retry-delay 2 -o "/tmp/vgmstream-linux.zip" \
        "https://github.com/vgmstream/vgmstream/releases/latest/download/vgmstream-linux.zip" || {
        echo "ERROR: failed to fetch vgmstream-cli" >&2
        return 1
    }
    unzip "/tmp/vgmstream-linux.zip" -d "/usr/local/bin" || {
        echo "ERROR: failed to unpack vgmstream-cli" >&2
        return 1
    }
    chmod +x "/usr/local/bin/vgmstream-cli"
    rm -f "/tmp/vgmstream-linux.zip"
fi

dl() {
    local region="${FFXI_REGION:-us}"
    local tag sub
    case "$region" in
        us) tag="FFXIFullSetup_US"; sub="us" ;;
        eu) tag="FFXIFullSetup_EU"; sub="eu" ;;
        *) echo "ERROR: unsupported FFXI_REGION '$region' (use us or eu)" >&2; return 1 ;;
    esac

    local cache_dir="${FFXI_CACHE_DIR:-/root/download/.ffxi-cache}"
    local install_dir="${FFXI_DIR}/ffxi"
    local work_dir="$cache_dir/.work"
    local base_url="https://gdl.square-enix.com/ffxi/download/$sub"
    local i pid name dest remote_size local_size

    mkdir -p "$cache_dir" "$install_dir" "$work_dir"

    local pids=()
    for i in 1 2 3 4 5; do
        if [ "$i" = "1" ]; then name="${tag}.part1.exe"; else name="${tag}.part${i}.rar"; fi
        dest="$cache_dir/$name"
        if [ -f "$dest" ]; then
            remote_size=$(curl -sIL --max-time 20 "$base_url/$name" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{len=$2} END{print len}')
            local_size=$(stat -c %s "$dest" 2>/dev/null || stat -f %z "$dest" 2>/dev/null)
            if [ -n "$remote_size" ] && [ "$remote_size" = "$local_size" ]; then
                echo "Volume $i/5 cached: $name"
                continue
            fi
        fi
        (
            echo "Downloading volume $i/5: $name"
            curl -fsSL --retry 5 --retry-delay 3 -C - -o "$dest" "$base_url/$name"
        ) &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            echo "ERROR: a volume download failed" >&2
            return 1
        fi
    done

    echo "Extracting FFXI .msi/.cab members from the 5 volumes..."
    ( cd "$work_dir" && unrar x -y -o+ "$cache_dir/${tag}.part1.exe" \
        'FFXIFullSetup_US/FINAL_FANTASY_XI/*.msi' \
        'FFXIFullSetup_US/FINAL_FANTASY_XI/*.cab' \
        'FFXIFullSetup_US/PlayOnline/*.msi' \
        'FFXIFullSetup_US/PlayOnline/*.cab' >/dev/null 2>&1 ) || return 1

    echo "Placing files per the MSI layout..."
    local msi_ffxi="$work_dir/FFXIFullSetup_US/FINAL_FANTASY_XI/FINAL_FANTASY_XI.msi"
    if [ -f "$msi_ffxi" ]; then
        ( cd "$(dirname "$msi_ffxi")" && msiextract --directory="$install_dir" FINAL_FANTASY_XI.msi ) || return 1
    fi

    local src="$install_dir/Program Files/PlayOnline/SquareEnix/FINAL FANTASY XI"
    if [ -d "$src" ]; then
        echo "Converting Sounds ... -> $install_dir"
        python3 /root/download/convert_ffxi_audio.py "$src"
        echo "Stripping the FFXI wrapper (ROM, ROM2, POL, pub ... -> $install_dir)"
        if [ "$(find "$src" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)" -gt 0 ]; then
            mv "$src"/* "$src"/.[!.]* "$install_dir"/ 2>/dev/null || mv "$src"/* "$install_dir"/ 2>/dev/null
        fi
        rmdir -p "$src" 2>/dev/null || true
    fi

    rm -rf "$work_dir"

    if [ ! -d "$install_dir/ROM/0" ]; then
        echo "ERROR: could not locate the unpacked FINAL FANTASY XI folder" >&2
        return 1
    fi
    echo "Retail client ready at: $install_dir"
}

echo "Installing FFXI game data"
mkdir -p ${FFXI_DIR}/ffxi
tar -xJf /root/download/xim.tar.xz -C ${FFXI_DIR}
if ! dl; then
    echo "ERROR: Failed to download and unpack the retail client"
    exit 1
fi
chown -R www-data:www-data ${FFXI_DIR}
echo "Installed FFXI game data"

# Configure Nginx to serve xim
echo "Configuring Nginx..."
mkdir -p /etc/nginx/ssl && \
    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
      -keyout /etc/nginx/ssl/xim.key \
      -out /etc/nginx/ssl/xim.crt \
      -subj "/CN=localhost" && \
    chmod 644 /etc/nginx/ssl/xim.crt && \
    chmod 600 /etc/nginx/ssl/xim.key
cat > /etc/nginx/sites-available/default <<EOF
server {
    listen 443 ssl;
    server_name localhost;

    ssl_certificate /etc/nginx/ssl/xim.crt;
    ssl_certificate_key /etc/nginx/ssl/xim.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    root ${FFXI_DIR};
    index index.html;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/javascript application/json;

    location / {
        try_files \$uri \$uri/ =404;
        add_header Access-Control-Allow-Origin *;
        add_header Cache-Control "no-cache";
    }

    location ~* \.js$ {
        add_header Access-Control-Allow-Origin *;
        add_header Cache-Control "public, max-age=3600, must-revalidate";
    }

    location /ffxi/landsandboat/ {
        alias ${FFXI_DIR}/landsandboat/;
        gzip off;
        add_header Accept-Ranges bytes;
        add_header Access-Control-Allow-Origin *;
        add_header Cache-Control "public, max-age=604800, immutable";
        try_files \$uri =404;
    }

    location /ffxi/ {
        alias ${FFXI_DIR}/ffxi/;
        gzip off;
        add_header Accept-Ranges bytes;
        add_header Access-Control-Allow-Origin *;
        add_header Cache-Control "public, max-age=604800, immutable";
        try_files \$uri =404;
    }

    location ~* \.(png|jpg|jpeg|gif|ico)$ {
        add_header Cache-Control "public, max-age=604800, immutable";
    }
}
EOF
systemctl restart nginx

echo "ffxi installation completed successfully!"
echo "You can access xim at: https://${DOMAIN_OR_IP}/, !!! https but not http"

echo "Cleaning up"
silent apt-get -y autoremove
silent apt-get -y autoclean
echo "Cleaned"

##############
