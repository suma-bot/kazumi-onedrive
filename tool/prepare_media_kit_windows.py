"""Use 7-Zip for the pinned media_kit archive on Windows build hosts."""

import json
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from urllib.request import url2pathname


def main() -> None:
    config = Path('.dart_tool/package_config.json').resolve(strict=True)
    with config.open(encoding='utf-8') as stream:
        packages = json.load(stream)['packages']
    entry, = (item for item in packages if item['name'] == 'media_kit')
    uri = urlsplit(urljoin(config.as_uri(), entry['rootUri']))
    if uri.scheme != 'file' or uri.netloc:
        raise SystemExit('Expected a local media_kit package.')
    root = Path(url2pathname(uri.path)).resolve(strict=True)
    if root.parent.name != 'media-kit-7b5dd6cd72cf7f98def6ad8a71f67f9817b296be':
        raise SystemExit('Re-evaluate 7-Zip compatibility for the new media_kit revision.')
    hook = root / 'hook' / 'src' / 'bundles.dart'
    with hook.open(encoding='utf-8') as stream:
        source = stream.read()
    anchor = '  // Windows ships bsdtar (including 7z support). Apple/Linux use tar for gzip.'
    marker = '  // Kazumi: some Windows bsdtar versions lack the LZMA codec.'
    if marker in source:
        print('media_kit already uses 7-Zip on Windows.')
        return
    if source.count(anchor) != 1:
        raise SystemExit('Unexpected media_kit extraction implementation.')
    patched = '''  // Kazumi: some Windows bsdtar versions lack the LZMA codec.
  if (Platform.isWindows && format == '7z') {
    final listing = await runNativeTool('7z.exe', [
      'l', '-slt', '-ba', '-sccUTF-8', archive.path,
    ]);
    var entries = 0;
    for (final line in const LineSplitter().convert(listing)) {
      if (line.startsWith('Path = ')) {
        checkedArchivePath(line.substring('Path = '.length));
        entries++;
      } else if (line.startsWith('Symbolic Link = ') ||
          line.startsWith('Hard Link = ')) {
        throw const FormatException('Links are not allowed in a Windows native archive');
      }
    }
    if (entries == 0) {
      throw const FormatException('Empty 7-Zip archive listing');
    }
    await runNativeTool('7z.exe', [
      'x', '-y', '-sccUTF-8', '-o${destination.path}', archive.path,
    ]);
    return;
  }
  // Apple/Linux use tar for gzip.'''
    with hook.open('w', encoding='utf-8', newline='\n') as stream:
        stream.write(source.replace(anchor, patched, 1))
    print('Prepared the pinned media_kit hook for Windows 7-Zip extraction.')


if __name__ == '__main__':
    main()
