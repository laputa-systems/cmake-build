"""Exercise the XML parsing paths of a CMake distribution: xml_operations.py <prefix> <work directory>."""

from __future__ import annotations

import http.server
import json
import os
import re
import subprocess
import sys
import threading
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import ClassVar

EXPAT_VERSION = '2.10.0'


class Distribution:
    def __init__(self, prefix: Path, work: Path) -> None:
        self.prefix = prefix.resolve()
        self.work = work.resolve()
        self.work.mkdir(parents=True, exist_ok=True)
        self.env = {key: value for key, value in os.environ.items() if key not in {'COBERTURADIR', 'COVFILE'}}
        self.env.update({'HOME': str(self.work), 'TMPDIR': str(self.work), 'LC_ALL': 'C.UTF-8'})

    def run(self, tool: str, *args: str | Path, cwd: Path,
            extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        result = subprocess.run([str(self.prefix / 'bin' / tool), *map(str, args)], cwd=cwd,
                                env={**self.env, **(extra or {})}, text=True, capture_output=True,
                                timeout=300, check=False)
        if result.returncode:
            raise RuntimeError(f'{tool} {args}: exit {result.returncode}\n{result.stdout}\n{result.stderr}')
        return result


def contains(text: str, expected: str) -> None:
    if expected not in text:
        raise RuntimeError(f'expected {expected!r} in {text[-6000:]!r}')


def version_reports_owned_expat(distribution: Distribution) -> None:
    dependencies = json.loads(distribution.run('cmake', '--version=json-v1', cwd=distribution.work).stdout)['dependencies']
    reported = [item for item in dependencies if item['name'] == 'expat']
    if reported != [{'name': 'expat', 'version': EXPAT_VERSION, 'type': 'system'}]:
        raise RuntimeError(f'cmake reports expat as {reported}')


class Dashboard(http.server.BaseHTTPRequestHandler):
    response: ClassVar[bytes] = b''
    received: ClassVar[list[bytes]] = []

    def do_PUT(self) -> None:
        length = int(self.headers['Content-Length'])
        Dashboard.received.append(self.rfile.read(length))
        self.send_response(200)
        self.send_header('Content-Type', 'text/xml')
        self.send_header('Content-Length', str(len(Dashboard.response)))
        self.end_headers()
        self.wfile.write(Dashboard.response)

    def log_message(self, format: str, *args: object) -> None:
        pass


def dashboard(distribution: Distribution, server: http.server.ThreadingHTTPServer) -> None:
    run, work = distribution.run, distribution.work
    project = work / 'dashboard'
    build = work / 'dashboard build'
    project.mkdir()
    (project / 'measure.cmake').write_text(
        'message("<CTestMeasurement type=\\"numeric/double\\" name=\\"elapsed\\">1.5</CTestMeasurement>")\n'
        'message("<DartMeasurement type=\\"text/string\\" name=\\"note\\">caf\u00e9 &amp; t&#xE9;a</DartMeasurement>")\n',
        encoding='utf-8')
    port = server.server_address[1]
    (project / 'CTestConfig.cmake').write_text(
        'set(CTEST_PROJECT_NAME XmlQualification)\n'
        f'set(CTEST_SUBMIT_URL "http://127.0.0.1:{port}/submit.php?project=XmlQualification")\n')
    (project / 'CMakeLists.txt').write_text(
        'cmake_minimum_required(VERSION 3.20)\n'
        'project(XmlQualification NONE)\n'
        'include(CTest)\n'
        'add_test(NAME measured COMMAND "${CMAKE_COMMAND}" -P "${CMAKE_SOURCE_DIR}/measure.cmake")\n')
    run('cmake', '-S', project, '-B', build, cwd=work)
    junit = work / 'junit.xml'
    run('ctest', '-T', 'Test', '--output-junit', junit, cwd=build)
    tag = (build / 'Testing/TAG').read_text().splitlines()[0]
    measurements = {
        item.get('name'): item.findtext('Value')
        for item in ET.parse(build / 'Testing' / tag / 'Test.xml').iter('NamedMeasurement')
    }
    if measurements.get('elapsed') != '1.5' or measurements.get('note') != 'caf\u00e9 & t\u00e9a':
        raise RuntimeError(f'Test.xml measurements are {measurements}')
    suite = ET.parse(junit).getroot()
    if suite.get('tests') != '1' or suite.get('failures') != '0':
        raise RuntimeError(f'JUnit report is {ET.tostring(suite)[:400]!r}')

    script = work / 'submit.cmake'
    script.write_text(
        f'set(CTEST_SOURCE_DIRECTORY "{project}")\n'
        f'set(CTEST_BINARY_DIRECTORY "{build}")\n'
        'ctest_start(Experimental APPEND)\n'
        'ctest_submit(PARTS Test RETRY_COUNT 0)\n')

    def submit(response: bytes) -> str:
        Dashboard.response = response
        Dashboard.received.clear()
        result = run('ctest', '-V', '-S', script, cwd=build)
        if len(Dashboard.received) != 1 or b'<Testing>' not in Dashboard.received[0]:
            raise RuntimeError('the dashboard did not receive Test.xml')
        return result.stdout + result.stderr

    accepted = submit(b'<cdash version="4.0">\n  <status>OK</status>\n  <message></message>\n  <buildId>42</buildId>\n</cdash>\n')
    contains(accepted, 'Submission successful')
    rejected = submit(b'<cdash version="4.0">\n  <status>ERROR</status>\n  <message>rejected by fixture</message>\n</cdash>\n')
    contains(rejected, 'Submission failed: rejected by fixture')
    contains(rejected, 'Errors occurred during submission.')
    malformed = submit(b'<cdash version="4.0">\n  <status>OK</status>\n  <message>broken</mesage>\n</cdash>\n')
    contains(malformed, 'Error parsing XML in stream at line 3: mismatched tag')


def cobertura(distribution: Distribution) -> None:
    run, work = distribution.run, distribution.work
    root = work / 'cobertura'
    source = root / 'src/org/cmake'
    source.mkdir(parents=True)
    (source / 'Covered.java').write_text(''.join(f'int line{number};\n' for number in range(1, 2001)))
    lines = ''.join(f'<line number="{number}" hits="{number % 3}" branch="false"/>\n' for number in range(1, 2001))
    document = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE coverage SYSTEM "http://cobertura.sourceforge.net/xml/coverage-04.dtd">\n'
        '<coverage line-rate="0.66" version="1.9.4.1">\n'
        f'<sources><source>{root}/src/</source></sources>\n'
        '<packages><package name="org.cmake"><classes>\n'
        '<class name="org.cmake.Covered" filename="org/cmake/Covered.java">\n'
        '<methods><method name="&lt;init&gt;" signature="()V"><lines></lines></method></methods>\n'
        f'<lines>\n{lines}</lines>\n'
        '</class></classes></package></packages></coverage>\n'
    )
    (root / 'coverage.xml').write_text(document)
    (root / 'DartConfiguration.tcl').write_text(f'SourceDirectory: {root}\nBuildDirectory: {root}\n')
    result = run('ctest', '-T', 'Coverage', '--debug', cwd=root, extra={'COBERTURADIR': str(root)})
    contains(result.stdout, 'Covered.java')
    totals = re.findall(r'(Covered LOC|Not covered LOC|Total LOC|Percentage Coverage):\s+([0-9.]+%?)', result.stdout)
    if totals != [('Covered LOC', '1334'), ('Not covered LOC', '666'), ('Total LOC', '2000'),
                  ('Percentage Coverage', '66.70%')]:
        raise RuntimeError(f'Cobertura totals are {totals}')

    (root / 'coverage.xml').write_text(document.replace('</class>', '</klass>'))
    broken = run('ctest', '-T', 'Coverage', cwd=root, extra={'COBERTURADIR': str(root)})
    contains(broken.stdout + broken.stderr, f'Error parsing XML in stream at line {document[:document.index("</class>")].count(chr(10)) + 1}: mismatched tag')


def ifw(distribution: Distribution) -> None:
    run, work = distribution.run, distribution.work
    project = work / 'ifw'
    build = work / 'ifw build'
    fixtures = work / 'ifw tools'
    for directory in (project, fixtures):
        directory.mkdir()
    (fixtures / 'binarycreator').write_text('#!/bin/sh\nfor last; do :; done\n: > "$last"\n')
    (fixtures / 'repogen').write_text(
        '#!/bin/sh\nfor last; do :; done\nmkdir -p "$last"\n'
        'printf \'%s\\n\' \'<Updates>\' \' <ApplicationName>{AnyApplication}</ApplicationName>\' '
        '\' <ApplicationVersion>1.0.0</ApplicationVersion>\' \' <Checksum>true</Checksum>\' '
        '\' <PackageUpdate><Name>core</Name><Description>caf\u00e9 &amp; tea</Description></PackageUpdate>\' '
        '\'</Updates>\' > "$last/Updates.xml"\n', encoding='utf-8')
    for tool in ('binarycreator', 'repogen'):
        (fixtures / tool).chmod(0o755)
    (project / 'logo.txt').write_text('resource\n')
    (project / 'resources.qrc').write_text(
        '<!DOCTYPE RCC><RCC version="1.0">\n<qresource>\n  <file>logo.txt</file>\n</qresource>\n</RCC>\n')
    (project / 'CMakeLists.txt').write_text(
        'cmake_minimum_required(VERSION 3.20)\n'
        'project(IfwQualification VERSION 1.0.0 LANGUAGES NONE)\n'
        'install(FILES logo.txt DESTINATION share COMPONENT core)\n'
        'set(CPACK_GENERATOR IFW)\n'
        f'set(CPACK_IFW_BINARYCREATOR_EXECUTABLE "{fixtures / "binarycreator"}")\n'
        f'set(CPACK_IFW_REPOGEN_EXECUTABLE "{fixtures / "repogen"}")\n'
        'set(CPACK_IFW_FRAMEWORK_VERSION 4.6.0)\n'
        'set(CPACK_DOWNLOAD_SITE "https://example.invalid/repository")\n'
        'set(CPACK_IFW_PACKAGE_RESOURCES "${CMAKE_CURRENT_SOURCE_DIR}/resources.qrc")\n'
        'include(CPack)\n'
        'include(CPackIFW)\n'
        'cpack_add_component(core)\n'
        'cpack_ifw_update_repository(mirror ADD URL "https://example.invalid/mirror" DISPLAY_NAME "caf\u00e9")\n',
        encoding='utf-8')
    run('cmake', '-S', project, '-B', build, cwd=work)
    run('cpack', '-G', 'IFW', '--config', build / 'CPackConfig.cmake', cwd=build)
    toplevels = [path.parent for path in (build / '_CPack_Packages').glob('*/IFW/*/repository')]
    if len(toplevels) != 1:
        raise RuntimeError(f'cpack produced IFW trees {toplevels}')
    copied = toplevels[0] / 'resources/logo.txt'
    if copied.read_text() != 'resource\n':
        raise RuntimeError('cpack did not copy the resource the .qrc file names')
    updates = ET.parse(toplevels[0] / 'repository/Updates.xml').getroot()
    repositories = [item.get('url') for item in updates.iter('Repository')]
    if repositories != ['https://example.invalid/mirror'] or updates.findtext('PackageUpdate/Description') != 'caf\u00e9 & tea':
        raise RuntimeError(f'cpack patched Updates.xml to {ET.tostring(updates, encoding="unicode")!r}')



def check(prefix: Path, work: Path) -> None:
    distribution = Distribution(prefix, work)
    version_reports_owned_expat(distribution)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Dashboard)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        dashboard(distribution, server)
    finally:
        server.shutdown()
        thread.join()
        server.server_close()
    cobertura(distribution)
    ifw(distribution)


if __name__ == '__main__':
    check(Path(sys.argv[1]), Path(sys.argv[2]))
    print('xml qualification: version report, CTest measurements, Test.xml, JUnit, CDash responses, '
          'Cobertura coverage and CPack IFW resources and repository updates passed')
