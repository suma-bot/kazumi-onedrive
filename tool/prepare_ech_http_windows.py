"""Work around MSVC C2026 in the locked ech_http 0.2.4 build hook.

Run after `flutter pub get`. Keep the original trust bundle byte for byte;
only change its C++ representation in this build's pub cache.
"""

import json
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from urllib.request import url2pathname


def main() -> None:
    config = Path('.dart_tool/package_config.json').resolve(strict=True)
    with config.open(encoding='utf-8') as stream:
        entries = json.load(stream)['packages']
    package, = (entry for entry in entries if entry['name'] == 'ech_http')
    uri = urlsplit(urljoin(config.as_uri(), package['rootUri']))
    if uri.scheme != 'file' or uri.netloc:
        raise SystemExit('Expected a local ech_http package directory.')
    root = Path(url2pathname(uri.path)).resolve(strict=True)
    if root.name != 'ech_http-0.2.4':
        raise SystemExit('Re-evaluate the Windows workaround for this ech_http version.')

    template = root / 'src' / 'ca_bundle.h.in'
    with template.open(encoding='utf-8') as stream:
        original = stream.read()
    old_marker = 'R"ECH_CA_BUNDLE(@EH_CA_PEM@)ECH_CA_BUNDLE"'
    generated_marker = '// ech_http 0.2.4: preserve PEM bytes for the MSVC string limit.'
    if old_marker not in original and not original.startswith(generated_marker):
        raise SystemExit('Unexpected ech_http certificate template.')

    pem = (root / 'src' / 'cacert.pem').read_bytes()
    if b'-----BEGIN CERTIFICATE-----' not in pem:
        raise SystemExit('The upstream PEM bundle is missing or invalid.')
    rows = '\n'.join(
        '    ' + ', '.join(f'0x{byte:02x}' for byte in pem[index:index + 24]) + ','
        for index in range(0, len(pem), 24)
    )
    header = f'''{generated_marker}
#pragma once
#include <string>
inline const std::string &eh_ca_bundle() {{
  static constexpr unsigned char pem[] = {{
{rows}
  }};
  static const std::string roots(reinterpret_cast<const char *>(pem), sizeof(pem));
  return roots;
}}
'''
    if original != header:
        with template.open('w', encoding='utf-8', newline='\n') as stream:
            stream.write(header)
    print(f'Prepared the ech_http Windows trust bundle ({len(pem)} unchanged bytes).')


if __name__ == '__main__':
    main()
