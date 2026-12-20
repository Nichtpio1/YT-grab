"""Prints the SideStore / AltStore source for the newest release. Usage: make_source.py TAG BETA IPA"""
import datetime
import json
import os
import sys

tag, beta, ipa = sys.argv[1], sys.argv[2], sys.argv[3]
repo = 'Nichtpio1/YT-grab'
raw = f'https://raw.githubusercontent.com/{repo}/main'
notes = open('ios/release-notes.md', encoding='utf-8').read().strip()
print(json.dumps({
    'name': 'YT Grab',
    'identifier': 'com.ytgrab.source',
    'sourceURL': f'{raw}/source.json',
    'iconURL': f'{raw}/ios/Resources/AppIcon.png',
    'tintColor': '#EE3849',
    'apps': [{
        'name': 'YT Grab',
        'bundleIdentifier': 'com.ytgrab.app',
        'developerName': 'Nichtpio1',
        'subtitle': 'Save YouTube videos and music',
        'localizedDescription': 'Download YouTube videos (MP4) and audio (M4A) with yt-dlp, whole playlists too, '
                                'optionally joined into one file. With a built-in YouTube: feeds, search, Shorts, '
                                'and your own recommendations after signing in.',
        'iconURL': f'{raw}/ios/Resources/AppIcon.png',
        'tintColor': '#EE3849',
        'category': 'utilities',
        'versions': [{
            'version': f'1.0.{beta}',   # a new version number for every beta, so SideStore offers the update
            'buildVersion': beta,
            'date': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'localizedDescription': notes,
            'downloadURL': f'https://github.com/{repo}/releases/download/{tag}/YT-Grab.ipa',
            'size': os.path.getsize(ipa),
            'minOSVersion': '16.0',
        }],
        'appPermissions': {
            'entitlements': [],
            'privacy': {'NSPhotoLibraryAddUsageDescription':
                        'YT Grab saves downloaded videos to Photos when you turn on "Also save to Photos".'},
        },
    }],
    'news': [],
}, indent=2))
