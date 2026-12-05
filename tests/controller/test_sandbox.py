from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import runpy
import struct
import subprocess
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, call, patch

from helpers import archive, file_sha256, workspace

import build
from buildsys import sandbox, sysroot
from buildsys import toolchain as compiler
from buildsys.inputs import Cache, Input, InputError, load_bootstrap
from buildsys.sysroot import SysrootError, check_link_trace, check_machine, elf_machine
from buildsys.targets import target
from buildsys.toolchain import (
    CLANG_VERSION,
    LLD_VERSION,
    TOOLS,
    ToolchainError,
    verify,
)

X86 = target("x86_64-unknown-linux-musl")
ARM = target("aarch64-unknown-linux-musl")


class ContainerTransportTests(unittest.TestCase):
    def test_docker_command_runs_from_the_requested_directory(self) -> None:
        with workspace() as directory, patch.dict(os.environ, {'PATH': str(directory)}):
            with self.assertRaisesRegex(sandbox.SandboxError, '^docker is not installed$'):
                sandbox.docker_path()
            docker = directory / 'docker'
            docker.write_text(
                '#!/bin/sh\n'
                'test "$#" -eq 1 || exit 90\n'
                'if test "$1" = timeout; then exec /bin/sleep 2; fi\n'
                'printf "%s:%s\\n" "$PWD" "$1"\n'
                'printf "fixture error\\n" >&2\n'
                'exit 19\n',
                encoding='utf-8',
            )
            docker.chmod(0o755)
            workdir = directory / 'fixture with spaces'
            workdir.mkdir()
            result = sandbox._docker('two words', cwd=workdir, timeout=10)
            self.assertEqual(result.args, [str(docker), 'two words'])
            self.assertEqual((result.returncode, result.stdout, result.stderr),
                             (19, f'{workdir}:two words\n', 'fixture error\n'))
            with self.assertRaises(subprocess.TimeoutExpired):
                sandbox._docker('timeout', cwd=workdir, timeout=0)
            probe = sandbox._probe([str(docker), 'another argument'], workdir, 8)
            self.assertEqual((probe.returncode, probe.stdout, probe.stderr),
                             (19, f'{workdir}:another argument\n', 'fixture error\n'))
            with self.assertRaises(subprocess.TimeoutExpired):
                sandbox._probe([str(docker), 'timeout'], workdir, 0)

    def test_docker_default_deadline_is_applied_to_the_command(self) -> None:
        with (
            patch.object(sandbox, 'docker_path', return_value='/fixture/docker'),
            patch.object(sandbox.subprocess, 'run') as invoke,
        ):
            sandbox._docker('inspect', 'image')
        invoke.assert_called_once()
        self.assertEqual(invoke.call_args.args, (['/fixture/docker', 'inspect', 'image'],))
        self.assertEqual(invoke.call_args.kwargs['timeout'], 600)

    def test_bridge_gateway_uses_only_successful_inspection_output(self) -> None:
        for code, output, expected in (
            (0, '  172.20.0.1\n', '172.20.0.1'),
            (0, ' \n', '172.17.0.1'),
            (3, '172.20.0.1\n', '172.17.0.1'),
        ):
            result = subprocess.CompletedProcess([], code, output, 'fixture')
            with self.subTest(code=code, output=output), patch.object(sandbox, '_docker', return_value=result) as docker:
                self.assertEqual(sandbox._host_gateway(), expected)
                docker.assert_called_once_with(
                    'network', 'inspect', 'bridge', '--format', '{{(index .IPAM.Config 0).Gateway}}',
                )

    def test_container_environment_requires_the_marker_to_be_a_file(self) -> None:
        with workspace() as directory, patch.object(sandbox, 'Path') as path:
            marker = directory / '.dockerenv'
            path.return_value = marker
            self.assertFalse(sandbox.in_container())
            marker.mkdir()
            self.assertFalse(sandbox.in_container())
            marker.rmdir()
            marker.touch()
            self.assertTrue(sandbox.in_container())
            self.assertEqual(path.call_args_list, [call('/.dockerenv')] * 3)

    def test_locked_image_fingerprint_uses_the_repository_inputs_and_target(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        dockerfile = build.BOOTSTRAP_LOCK.parent / 'docker' / 'builder.Dockerfile'
        with workspace() as directory:
            root = directory / 'fixture'
            (root / 'buildsys').mkdir(parents=True)
            staged_dockerfile = root / 'docker' / 'builder.Dockerfile'
            staged_dockerfile.parent.mkdir()
            staged_dockerfile.write_bytes(dockerfile.read_bytes())
            (root / 'bootstrap.lock.json').write_bytes(build.BOOTSTRAP_LOCK.read_bytes())
            with patch.object(sandbox, '__file__', str(root / 'buildsys' / 'sandbox.py')):
                x86 = sandbox._locked_image_fingerprint(X86)
                arm = sandbox._locked_image_fingerprint(ARM)
            self.assertNotEqual(x86, arm)
            self.assertEqual(x86, sandbox.image_fingerprint(lock, X86, dockerfile))
            self.assertEqual(arm, sandbox.image_fingerprint(lock, ARM, dockerfile))



class ReferenceImageTests(unittest.TestCase):
    def test_sealed_container_protects_declared_read_only_inputs(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'container-id\n', '')
        inspection = subprocess.CompletedProcess([], 0, json.dumps([{'HostConfig': {'NetworkMode': 'none'}}]), '')
        started = subprocess.CompletedProcess([], 0, '', '')
        removed = subprocess.CompletedProcess([], 0, '', '')
        with workspace() as directory, patch.object(sandbox, '_docker', side_effect=[created, inspection, started, removed]) as docker:
            inputs = directory / 'inputs'
            output = directory / 'output'
            inputs.mkdir()
            output.mkdir()
            result = sandbox.run_sealed('image', ['test'], target=X86, mounts=[(inputs, '/inputs'), (output, '/output')],
                                        read_only=frozenset({'/inputs'}))
            self.assertEqual(result.networks, {})
            create = docker.call_args_list[0].args
            self.assertIn(f'{inputs}:/inputs:ro', create)
            self.assertIn(f'{output}:/output:rw', create)
            self.assertEqual(create[create.index('--workdir') + 1], '/src')
            self.assertEqual(docker.call_args_list[2], call('start', '--attach', 'container-id', timeout=3600))
        with patch.object(sandbox, '_docker') as docker:
            with self.assertRaisesRegex(sandbox.SandboxError, '^read-only destinations must be declared mounts$'):
                sandbox.run_sealed('image', ['test'], target=X86, mounts=[], read_only=frozenset({'/missing'}))
            docker.assert_not_called()

    def test_sealed_execution_forwards_exit_output_and_timeout(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'candidate-container\n', '')
        inspection = subprocess.CompletedProcess([], 0, json.dumps([{
            'HostConfig': {'NetworkMode': 'none'}, 'NetworkSettings': {'Networks': {}},
        }]), '')
        started = subprocess.CompletedProcess([], 7, 'child output\n', 'child error\n')
        removed = subprocess.CompletedProcess([], 0, '', '')
        with (
            workspace() as directory,
            patch.object(sandbox, '_docker', side_effect=[created, inspection, started, removed]) as docker,
            patch.object(sandbox.os, 'getuid', return_value=1080),
            patch.object(sandbox.os, 'getgid', return_value=2104),
        ):
            source = directory / 'source with spaces'
            target_dir = directory / 'output'
            result = sandbox.run_sealed(
                'locked-image', ['python3', 'build.py', 'test'], target=ARM,
                mounts=[(source, '/source'), (target_dir, '/output')],
                read_only=frozenset({'/source'}), env={'TMPDIR': '/output/tmp', 'MODE': 'fixture'},
                workdir='/output', timeout=23,
            )
            self.assertEqual(result, sandbox.SealedResult(7, 'child output\n', 'child error\n', 'none', {}))
            self.assertEqual(docker.call_args_list, [
                call('create', '--network', 'none', '--platform', ARM.docker_platform,
                     '--user', '1080:2104', '--workdir', '/output', '--volume', f'{source}:/source:ro',
                     '--volume', f'{target_dir}:/output:rw', '--env', 'TMPDIR=/output/tmp',
                     '--env', 'MODE=fixture', 'locked-image', 'python3', 'build.py', 'test'),
                call('inspect', 'candidate-container'),
                call('start', '--attach', 'candidate-container', timeout=23),
                call('rm', '--force', 'candidate-container'),
            ])

    def test_networked_execution_forwards_supported_options_and_network_evidence(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'candidate-container\n', '')
        networks: dict[str, object] = {'bridge': {'Driver': 'bridge'}}
        inspection = subprocess.CompletedProcess([], 0, json.dumps([{
            'HostConfig': {'NetworkMode': 'bridge'}, 'NetworkSettings': {'Networks': networks},
        }]), '')
        started = subprocess.CompletedProcess([], 0, 'child output\n', '')
        removed = subprocess.CompletedProcess([], 0, '', '')
        with workspace() as directory:
            source = directory / 'input'
            for custom in (False, True):
                with (
                    self.subTest(custom=custom),
                    patch.object(sandbox, '_docker', side_effect=[created, inspection, started, removed]) as docker,
                ):
                    mounts = [(source, '/input')]
                    if custom:
                        result = sandbox.run_networked(
                            'locked-image', ['test'], target=ARM, mounts=mounts,
                            workdir='/input', timeout=17, env={'MODE': 'fixture'},
                            read_only=frozenset({'/input'}),
                        )
                    else:
                        result = sandbox.run_networked('locked-image', ['test'], target=ARM, mounts=mounts)
                    self.assertEqual(result, sandbox.SealedResult(0, 'child output\n', '', 'bridge', networks))
                    create = docker.call_args_list[0].args
                    self.assertEqual(create[create.index('--workdir') + 1], '/input' if custom else '/src')
                    self.assertIn(f'{source}:/input:{"ro" if custom else "rw"}', create)
                    self.assertEqual(create[-2:], ('locked-image', 'test'))
                    if custom:
                        self.assertIn('MODE=fixture', create)
                    self.assertEqual(
                        docker.call_args_list[2], call('start', '--attach', 'candidate-container', timeout=17 if custom else 3600),
                    )

    def test_missing_inspection_network_mode_keeps_the_child_from_starting(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'candidate-container\n', '')
        inspection = subprocess.CompletedProcess([], 0, '[{}]', '')
        removed = subprocess.CompletedProcess([], 0, '', '')
        with (
            patch.object(sandbox, '_docker', side_effect=[created, inspection, removed]) as docker,
            self.assertRaisesRegex(sandbox.SandboxError, '^container network mode is not none$'),
        ):
            sandbox.run_sealed('image', ['build'], target=X86, mounts=[])
        self.assertEqual(docker.call_args_list[1:], [
            call('inspect', 'candidate-container'), call('rm', '--force', 'candidate-container'),
        ])

    def test_cleanup_failure_preserves_the_original_inspection_failure(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'candidate-container\n', '')
        inspection = subprocess.CompletedProcess([], 7, '', 'cannot inspect\n')
        removed = subprocess.CompletedProcess([], 6, '', 'cannot remove\n')
        with (
            patch.object(sandbox, '_docker', side_effect=[created, inspection, removed]) as docker,
            contextlib.redirect_stderr(io.StringIO()) as stderr,
            self.assertRaisesRegex(sandbox.SandboxError, r'^inspect container failed \(7\): cannot inspect$'),
        ):
            sandbox.run_sealed('image', ['build'], target=X86, mounts=[])
        self.assertEqual(docker.call_args_list[1:], [
            call('inspect', 'candidate-container'),
            call('rm', '--force', 'candidate-container'),
        ])
        self.assertEqual(stderr.getvalue(), 'container cleanup failed: remove container failed (6): cannot remove\n')

    def test_create_failure_stops_before_inspection_and_cleanup(self) -> None:
        failed = subprocess.CompletedProcess([], 12, '', 'cannot create\n')
        with (
            patch.object(sandbox, '_docker', return_value=failed) as docker,
            self.assertRaisesRegex(sandbox.SandboxError, r'^create none container failed \(12\): cannot create$'),
        ):
            sandbox.run_sealed('image', ['build'], target=X86, mounts=[])
        self.assertEqual(docker.call_count, 1)

    def test_fetch_uses_locked_reference_index(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        with patch.object(sandbox, "_docker", return_value=subprocess.CompletedProcess([], 0, "", "")) as docker:
            sandbox.pull_reference(lock, X86.docker_platform)
        docker.assert_called_once_with("pull", "--platform", X86.docker_platform, lock.reference_image)

    def test_networked_container_rejects_wrong_mode_and_cleans_up(self) -> None:
        created = subprocess.CompletedProcess([], 0, "container-id\n", "")
        inspection = subprocess.CompletedProcess([], 0, json.dumps([{"HostConfig": {"NetworkMode": "none"}}]), "")
        removed = subprocess.CompletedProcess([], 0, "", "")
        with patch.object(sandbox, "_docker", side_effect=[created, inspection, removed]) as docker, self.assertRaisesRegex(sandbox.SandboxError, "not bridge"):
            sandbox.run_networked("image", ["test"], target=X86, mounts=[])
        self.assertEqual(docker.call_args_list[-1].args, ("rm", "--force", "container-id"))

    def test_container_cleanup_failure_is_reported(self) -> None:
        created = subprocess.CompletedProcess([], 0, "container-id\n", "")
        inspection = subprocess.CompletedProcess([], 0, json.dumps([{"HostConfig": {"NetworkMode": "bridge"}}]), "")
        started = subprocess.CompletedProcess([], 0, "ok", "")
        removed = subprocess.CompletedProcess([], 1, "", "remove failed")
        with patch.object(sandbox, "_docker", side_effect=[created, inspection, started, removed]), self.assertRaisesRegex(sandbox.SandboxError, "remove failed"):
            sandbox.run_networked("image", ["test"], target=X86, mounts=[])

    def test_pull_builder_base_uses_locked_image_and_checks_docker_inspection(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        reference = lock.builder_base
        successful = subprocess.CompletedProcess([], 0, '', '')
        inspect_failed = subprocess.CompletedProcess([], 17, '', 'image unavailable\n')
        with (
            patch.object(sandbox, '_docker', side_effect=[successful, inspect_failed]) as docker,
            self.assertRaises(sandbox.SandboxError) as error,
        ):
            sandbox.pull_image(lock, ARM.docker_platform)
        self.assertEqual(str(error.exception), f'inspect {reference} failed (17): image unavailable')
        self.assertEqual(docker.call_args_list, [
            call('pull', '--platform', ARM.docker_platform, reference),
            call('image', 'inspect', '--format', '{{.Id}}', reference),
        ])

    def test_failed_pull_diagnoses_the_locked_image_being_fetched(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        failed = subprocess.CompletedProcess([], 12, '', 'pull unavailable\n')
        for command, reference in (
            (sandbox.pull_image, lock.builder_base),
            (sandbox.pull_reference, lock.reference_image),
        ):
            with (
                self.subTest(reference=reference),
                patch.object(sandbox, '_docker', return_value=failed) as docker,
                self.assertRaises(sandbox.SandboxError) as error,
            ):
                command(lock, ARM.docker_platform)
            self.assertEqual(str(error.exception), f'pull {reference} failed (12): pull unavailable')
            docker.assert_called_once_with('pull', '--platform', ARM.docker_platform, reference)

    def test_vendoring_passes_the_requested_target_and_reports_process_output(self) -> None:
        for code in (0, 19):
            with (
                self.subTest(code=code),
                workspace() as directory,
                patch.object(sandbox.os, 'getuid', return_value=1080),
                patch.object(sandbox.os, 'getgid', return_value=2104),
                patch.object(sandbox, '_docker', return_value=subprocess.CompletedProcess(
                    [], code, 'cargo output\n', 'cargo stderr\n',
                )) as docker,
                contextlib.redirect_stdout(io.StringIO()) as stdout,
            ):
                if code:
                    with self.assertRaises(sandbox.SandboxError) as error:
                        sandbox.run_fetch('locked-image', ARM, directory, ARM.triple)
                    self.assertEqual(str(error.exception), 'Rust vendoring failed (19):\ncargo output\n\ncargo stderr\n')
                    self.assertEqual(stdout.getvalue(), '')
                else:
                    sandbox.run_fetch('locked-image', ARM, directory, ARM.triple)
                    self.assertEqual(stdout.getvalue(), 'cargo output\n')
                docker.assert_called_once_with(
                    'run', '--rm', '--network', 'bridge', '--platform', ARM.docker_platform,
                    '--user', '1080:2104', '--workdir', '/src',
                    '--volume', f'{directory}:/src:rw', '--env', 'TMPDIR=/src/.work/tmp',
                    '--env', 'PYTHONPATH=/src', 'locked-image',
                    'python3', 'build.py', 'fetch', '--target', ARM.triple, '--vendor-in-container',
                    timeout=1800,
                )

    def test_reference_runtime_seals_the_copy_and_writes_the_loader_search_path(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'runtime-source\n', '')
        successful = subprocess.CompletedProcess([], 0, '', '')
        with workspace() as directory, patch.object(sandbox, '_docker', side_effect=[created, *([successful] * 5)]) as docker:
            runtime = directory / 'generation' / 'runtime'
            sandbox.copy_reference_runtime('locked-reference', ARM, runtime)
            self.assertEqual(docker.call_args_list, [
                call('create', '--network', 'none', '--platform', ARM.docker_platform, 'locked-reference'),
                call('cp', '--follow-link', 'runtime-source:/usr/lib', str(runtime / 'usr')),
                call('cp', '--follow-link', 'runtime-source:/usr/bin/python3', str(runtime / 'usr/python3')),
                call('cp', '--follow-link', 'runtime-source:/usr/bin/make', str(runtime / 'usr/make')),
                call('cp', '--follow-link', 'runtime-source:/lib', str(runtime / 'lib')),
                call('rm', '--force', 'runtime-source'),
            ])
            self.assertEqual(
                sorted(entry.relative_to(runtime).as_posix() for entry in runtime.rglob('*')),
                ['etc', f'etc/ld-musl-{ARM.machine}.path', 'usr'],
            )
            self.assertEqual(
                (runtime / 'etc' / f'ld-musl-{ARM.machine}.path').read_bytes(),
                b'/opt/alpine/lib:/opt/alpine/usr/lib\n',
            )

    def test_reference_runtime_create_failure_does_not_copy_or_remove(self) -> None:
        failed = subprocess.CompletedProcess([], 11, '', 'cannot create\n')
        with (
            workspace() as directory,
            patch.object(sandbox, '_docker', return_value=failed) as docker,
            self.assertRaises(sandbox.SandboxError) as error,
        ):
            sandbox.copy_reference_runtime('locked-reference', X86, directory / 'runtime')
        self.assertEqual(str(error.exception), 'create reference runtime source failed (11): cannot create')
        docker.assert_called_once_with('create', '--network', 'none', '--platform', X86.docker_platform, 'locked-reference')

    def test_reference_copy_failure_takes_precedence_over_cleanup_failure(self) -> None:
        created = subprocess.CompletedProcess([], 0, 'runtime-source\n', '')
        failed = subprocess.CompletedProcess([], 7, '', 'copy failed\n')
        cleanup = subprocess.CompletedProcess([], 8, '', 'remove failed\n')
        with (
            workspace() as directory,
            patch.object(sandbox, '_docker', side_effect=[created, failed, cleanup]) as docker,
            contextlib.redirect_stderr(io.StringIO()) as stderr,
            self.assertRaises(sandbox.SandboxError) as error,
        ):
            sandbox.copy_reference_runtime('locked-reference', X86, directory / 'runtime')
        self.assertEqual(str(error.exception), 'copy /usr/lib from reference runtime source failed (7): copy failed')
        self.assertEqual(stderr.getvalue(), 'container cleanup failed: remove reference runtime source failed (8): remove failed\n')
        self.assertEqual(docker.call_args_list[-1], call('rm', '--force', 'runtime-source'))

    def test_reference_runtime_copy_failure_removes_container(self) -> None:
        created = subprocess.CompletedProcess([], 0, "container-id\n", "")
        failed = subprocess.CompletedProcess([], 1, "", "copy failed")
        removed = subprocess.CompletedProcess([], 0, "", "")
        with workspace() as directory, patch.object(sandbox, "_docker", side_effect=[created, failed, removed]) as docker, self.assertRaisesRegex(sandbox.SandboxError, "copy failed"):
            sandbox.copy_reference_runtime("image", X86, directory / "runtime")
        self.assertEqual(docker.call_args_list[-1].args, ("rm", "--force", "container-id"))


class BuilderImageContextTests(unittest.TestCase):
    def test_stable_builder_context_stages_only_native_verified_apks(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        self.assertEqual(
            build.DOCKERFILE.read_text().splitlines()[0],
            f'FROM {lock.builder_base} AS base',
        )
        for machine in (X86, ARM):
            with self.subTest(target=machine.triple), workspace() as directory:
                inputs = []
                payloads = {}
                cache = Cache(directory / 'cache', offline=True)
                seed = directory / 'seed'
                for item in lock.targets[machine.triple]:
                    if item.target != machine.triple:
                        inputs.append(item)
                        continue
                    name = Path(item.url).name
                    body = name.encode('utf-8')
                    seed.write_bytes(body)
                    fixture = replace(item, sha256=hashlib.sha256(body).hexdigest(), size=len(body))
                    cache.store(seed, fixture)
                    inputs.append(fixture)
                    payloads[name] = body
                prepared = replace(lock, targets={**lock.targets, machine.triple: tuple(inputs)})
                fingerprint = sandbox.image_fingerprint(prepared, machine, build.DOCKERFILE)
                expected_tag = f'cmake-build-builder:{fingerprint[:16]}'
                context_root = directory / 'contexts'
                context = context_root / fingerprint
                if machine == X86:
                    context.mkdir(parents=True)
                    (context / 'stale').write_text('previous build')
                missing = subprocess.CompletedProcess([], 1, '', 'no image')
                complete = subprocess.CompletedProcess([], 0, '', '')
                with patch.object(sandbox, '_docker', side_effect=[missing, complete, complete]) as docker:
                    self.assertEqual(sandbox.build_image(prepared, machine, build.DOCKERFILE, cache, context_root), expected_tag)
                    self.assertEqual(sandbox.build_image(prepared, machine, build.DOCKERFILE, cache, context_root), expected_tag)
                self.assertEqual(docker.call_args_list, [
                    call('image', 'inspect', expected_tag),
                    call('build', '--network', 'none', '--platform', machine.docker_platform,
                         '--tag', expected_tag, '--file', str(context / 'Dockerfile'), str(context), timeout=1800),
                    call('image', 'inspect', expected_tag),
                ])
                self.assertEqual((context / 'Dockerfile').read_bytes(), build.DOCKERFILE.read_bytes())
                self.assertEqual({apk.name: apk.read_bytes() for apk in (context / 'apks').iterdir()}, payloads)
                self.assertEqual({entry.name for entry in context.iterdir()}, {'Dockerfile', 'apks'})
                failed = subprocess.CompletedProcess([], 7, '', 'fixture build failed')
                with (
                    patch.object(sandbox, '_docker', side_effect=[missing, failed]),
                    self.assertRaisesRegex(sandbox.SandboxError, f'^build {expected_tag} failed \\(7\\): fixture build failed$'),
                ):
                    sandbox.build_image(prepared, machine, build.DOCKERFILE, cache, context_root)

    def test_image_fingerprint_depends_on_base_and_apks_but_excludes_rust_components(self) -> None:
        lock = load_bootstrap(build.BOOTSTRAP_LOCK)
        with workspace() as directory:
            dockerfile = directory / 'Dockerfile'
            dockerfile.write_bytes(build.DOCKERFILE.read_bytes())
            fingerprint = sandbox.image_fingerprint(lock, X86, dockerfile)
            inputs = lock.targets[X86.triple]
            material = {
                'base': lock.builder_base,
                'platform': X86.docker_platform,
                'dockerfile': hashlib.sha256(dockerfile.read_bytes()).hexdigest(),
                'packages': sorted((item.name, item.version, item.sha256) for item in inputs if item.target == X86.triple),
            }
            canonical = json.dumps(material, sort_keys=True, separators=(',', ':')).encode()
            self.assertEqual(fingerprint, hashlib.sha256(canonical).hexdigest())
            self.assertNotEqual(sandbox.image_fingerprint(lock, ARM, dockerfile), fingerprint)
            changed_base = replace(lock, builder_base=f'alpine@sha256:{"a" * 64}')
            self.assertNotEqual(sandbox.image_fingerprint(changed_base, X86, dockerfile), fingerprint)
            entries = lock.targets[X86.triple]
            for role, should_change in ((X86.triple, True), ('all', False)):
                changed = tuple(replace(entry, sha256='f' * 64) if entry.target == role else entry for entry in entries)
                variant = replace(lock, targets={**lock.targets, X86.triple: changed})
                self.assertEqual(
                    sandbox.image_fingerprint(variant, X86, dockerfile) != fingerprint,
                    should_change,
                )
            reversed_items = replace(lock, targets={**lock.targets, X86.triple: tuple(reversed(entries))})
            self.assertEqual(sandbox.image_fingerprint(reversed_items, X86, dockerfile), fingerprint)
            original = dockerfile.read_bytes()
            modified = original.replace(b'WORKDIR /src', b'WORKDIR /tmp')
            self.assertEqual(len(original), len(modified))
            self.assertNotEqual(original, modified)
            dockerfile.write_bytes(modified)
            self.assertNotEqual(sandbox.image_fingerprint(lock, X86, dockerfile), fingerprint)


def fake_toolchain(directory: Path, *, clang_version: str = CLANG_VERSION, lld: str = LLD_VERSION) -> Path:
    binary = directory / "bin"
    binary.mkdir(parents=True)
    for name in TOOLS:
        path = binary / name
        if name in ("clang", "clang++"):
            body = f"#!/bin/sh\necho '{clang_version}'\n"
        elif name == "ld.lld":
            body = f"#!/bin/sh\necho '{lld} (compatible with GNU linkers)'\n"
        else:
            body = "#!/bin/sh\necho 'LLVM version 23.1.5'\n"
        path.write_text(body)
        path.chmod(0o755)
    return directory


def elf_header(machine: int, *, order: int = 1) -> bytes:
    machine_field = struct.pack("<H" if order == 1 else ">H", machine)
    return b"\x7fELF" + bytes([2, order, 1]) + bytes(9) + bytes(2) + machine_field


class ToolchainTests(unittest.TestCase):
    def test_doctor_rejects_shadowed_or_wrong_version_clang(self) -> None:
        with workspace() as directory:
            tc = fake_toolchain(directory / "tc")
            shadow = directory / "shadow"
            shadow.mkdir()
            clang = shadow / "clang"
            clang.write_text("#!/bin/sh\nexit 0\n")
            clang.chmod(0o755)
            with patch.object(build, "_toolchain_directory", return_value=tc), patch.dict(os.environ, {"PATH": str(shadow)}), patch("sys.stdout"):
                self.assertEqual(build.main(["doctor", "--target", X86.triple]), 1)
            (tc / "bin/clang").write_text("#!/bin/sh\necho 'clang version 22.0.0'\n")
            with patch.object(build, "_toolchain_directory", return_value=tc), patch.dict(os.environ, {"PATH": str(tc / "bin")}), patch("sys.stdout"):
                self.assertEqual(build.main(["doctor", "--target", X86.triple]), 1)

    def test_accepts_pinned_identity(self) -> None:
        with workspace() as directory:
            toolchain = fake_toolchain(directory / "tc")
            for description in (X86, ARM):
                with self.subTest(target=description.triple):
                    environ = {"PATH": str(toolchain / "bin")}
                    with patch.object(compiler.subprocess, "run", wraps=subprocess.run) as run:
                        report = verify(toolchain, description, environ=environ)
                    self.assertEqual([launch.args[0] for launch in run.call_args_list], [
                        [str(toolchain / "bin/clang"), "--version"],
                        [str(toolchain / "bin/ld.lld"), "--version"],
                    ])
                    for launch in run.call_args_list:
                        self.assertEqual(launch.kwargs.get("env"), environ)
                        self.assertEqual(launch.kwargs.get("timeout"), 60)
                    self.assertEqual(report, {
                        "release": compiler.LLVM_RELEASE,
                        "release_target_commit": compiler.RELEASE_TARGET_COMMIT,
                        "clang": CLANG_VERSION,
                        "lld": f"{LLD_VERSION} (compatible with GNU linkers)",
                        "target": description.triple,
                        "tools": {name: str((toolchain / "bin" / name).resolve()) for name in TOOLS},
                    })

    def test_checks_every_tool_before_invoking_the_compiler(self) -> None:
        with workspace() as directory:
            toolchain = directory / "toolchain"
            with self.assertRaisesRegex(ToolchainError, r": missing bin directory$"):
                verify(toolchain, ARM, environ={})
            fake_toolchain(toolchain)
            binary = toolchain / "bin/llvm-readelf"
            binary.unlink()
            with self.assertRaisesRegex(ToolchainError, r"/llvm-readelf: missing$"):
                verify(toolchain, ARM, environ={})
            binary.write_text("fixture")
            binary.chmod(0o644)
            with self.assertRaisesRegex(ToolchainError, r"/llvm-readelf: not executable$"):
                verify(toolchain, ARM, environ={})
            binary.unlink()
            external = directory / "other-readelf"
            external.write_text("#!/bin/sh\nexit 0\n")
            external.chmod(0o755)
            binary.symlink_to(external)
            with self.assertRaisesRegex(ToolchainError, r"/llvm-readelf: resolves outside "):
                verify(toolchain, ARM, environ={})

    def test_reports_compiler_launch_and_version_process_failures(self) -> None:
        with workspace() as directory:
            toolchain = fake_toolchain(directory / "toolchain")
            clang = toolchain / "bin/clang"
            environ = {"PATH": str(toolchain / "bin"), "FIXTURE_NAME": "locked compiler"}
            clang.write_text("#!/bin/sh\nprintf ' %s \\n' \"$FIXTURE_NAME\" >&2\nexit 23\n")
            with self.assertRaisesRegex(ToolchainError, r"/clang: exit 23: locked compiler$"):
                verify(toolchain, X86, environ=environ)
            clang.write_text("#!/nonexistent-controller-test-interpreter\n")
            with self.assertRaisesRegex(ToolchainError, r"/clang: cannot execute: "):
                verify(toolchain, X86, environ=environ)
            clang.write_text("#!/bin/sh\nexit 0\n")
            with self.assertRaisesRegex(ToolchainError, r"clang version 'missing'"):
                verify(toolchain, X86, environ=environ)
            clang.write_text(f"#!/bin/sh\necho '{CLANG_VERSION}'\n")
            (toolchain / "bin/ld.lld").write_text("#!/bin/sh\nexit 0\n")
            with self.assertRaisesRegex(ToolchainError, r"ld.lld version 'missing'"):
                verify(toolchain, X86, environ=environ)

    def test_installs_flat_and_wrapped_archives_and_rejects_replacement(self) -> None:
        for prefix, readme in (("", "README"), ("", "share/README"), ("llvm-release/", "README")):
            with self.subTest(prefix=prefix, readme=readme), workspace() as directory:
                source = archive(directory / "llvm.tar.gz", [
                    (f"{prefix}bin/clang", b"fixture compiler", None),
                    (f"{prefix}{readme}", b"fixture release", None),
                ])
                destination = directory / "installed"
                staging = directory / ".installed.extract"
                staging.mkdir()
                (staging / "stale").touch()
                self.assertEqual(compiler.install(source, destination), destination)
                self.assertEqual(
                    sorted(path.name for path in destination.iterdir()),
                    sorted(["bin", Path(readme).parts[0]]),
                )
                self.assertEqual((destination / "bin/clang").read_bytes(), b"fixture compiler")
                self.assertFalse(staging.exists())
                with self.assertRaisesRegex(ToolchainError, r"/installed: already exists$"):
                    compiler.install(source, destination)
                self.assertEqual((destination / readme).read_bytes(), b"fixture release")

    def test_install_removes_partially_extracted_staging_after_failure(self) -> None:
        with workspace() as directory:
            source = directory / "broken.tar.gz"
            destination = directory / "installed"
            staging = directory / ".installed.extract"

            def fail_extraction(archive_path: Path, extracted: Path) -> Path:
                self.assertEqual(archive_path, source)
                self.assertEqual(extracted, staging)
                extracted.mkdir()
                (extracted / "partial").touch()
                raise InputError("truncated fixture archive")

            with (patch.object(compiler, "safe_extract", side_effect=fail_extraction),
                  self.assertRaisesRegex(InputError, r"^truncated fixture archive$")):
                compiler.install(source, destination)
            self.assertFalse(destination.exists())
            self.assertFalse(staging.exists())

    def test_musl_flags_and_tool_environment_use_the_requested_target(self) -> None:
        floors = {X86: ["-march=x86-64-v3", "-madx", "-maes", "-mpclmul"], ARM: ["-march=armv8-a+crypto"]}
        for description, floor in floors.items():
            with self.subTest(target=description.triple), workspace() as directory:
                toolchain = directory / "fixture toolchain"
                sysroot = directory / "fixture sysroot"
                flags = [f"--target={description.triple}", f"--sysroot={sysroot}", *floor,
                         "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
                self.assertEqual(compiler.flags(description, sysroot), flags)
                self.assertEqual(compiler.cxx_flags(description, sysroot), [*flags, "-stdlib=libc++"])
                self.assertEqual(compiler.environment(toolchain, description), {
                    "CC": str(toolchain / "bin/clang"),
                    "CXX": str(toolchain / "bin/clang++"),
                    "AR": str(toolchain / "bin/llvm-ar"),
                    "RANLIB": str(toolchain / "bin/llvm-ranlib"),
                    "NM": str(toolchain / "bin/llvm-nm"),
                    "STRIP": str(toolchain / "bin/llvm-strip"),
                    "OBJCOPY": str(toolchain / "bin/llvm-objcopy"),
                    "READELF": str(toolchain / "bin/llvm-readelf"),
                    "TARGET": description.triple,
                })

    def test_wrong_version_string_fails(self) -> None:
        with workspace() as directory:
            toolchain = fake_toolchain(directory / "tc", clang_version="clang version 22.0.0")
            with self.assertRaisesRegex(ToolchainError, r"clang version 'clang version 22\.0\.0' !="):
                verify(toolchain, X86, environ={"PATH": str(directory / "empty")})

    def test_lld_version_prefix_is_not_enough(self) -> None:
        with workspace() as directory:
            toolchain = fake_toolchain(directory / "tc", lld="LLD 23.1.50")
            with self.assertRaisesRegex(ToolchainError, r"ld\.lld version 'LLD 23\.1\.50 .*' !="):
                verify(toolchain, X86, environ={"PATH": str(directory / "empty")})

    def test_path_shadowing_fails_even_when_earlier_tools_are_absent(self) -> None:
        for name in ("clang", "llvm-ar"):
            with self.subTest(tool=name), workspace() as directory:
                toolchain = fake_toolchain(directory / "tc")
                elsewhere = directory / "elsewhere"
                elsewhere.mkdir()
                fake = elsewhere / name
                fake.write_text("#!/bin/sh\nexit 0\n")
                fake.chmod(0o755)
                with self.assertRaisesRegex(ToolchainError, f"{name} resolves outside the pinned toolchain"):
                    verify(toolchain, X86, environ={"PATH": str(elsewhere)})


class MachineTests(unittest.TestCase):
    def test_wrong_machine_fails(self) -> None:
        with workspace() as directory:
            artifact = directory / "arm.bin"
            artifact.write_bytes(elf_header(ARM.elf_machine))
            self.assertEqual(elf_machine(artifact), ARM.elf_machine)
            with self.assertRaisesRegex(SysrootError, "e_machine 183 != 62"):
                check_machine(artifact, X86)

    def test_not_an_elf_fails(self) -> None:
        with workspace() as directory:
            artifact = directory / "text"
            artifact.write_bytes(b"not an elf")
            with self.assertRaisesRegex(SysrootError, "not an ELF"):
                elf_machine(artifact)


    def test_elf_byte_order_and_header_bounds(self) -> None:
        with workspace() as directory:
            artifact = directory / "loader"
            for order in (1, 2):
                artifact.write_bytes(elf_header(ARM.elf_machine, order=order) + b"\xa5")
                self.assertEqual(elf_machine(artifact), ARM.elf_machine)
                check_machine(artifact, ARM)
            for malformed in (b"\x7fELF" + bytes(15), b"\x7fABC" + bytes(16)):
                artifact.write_bytes(malformed)
                with self.assertRaises(SysrootError) as error:
                    elf_machine(artifact)
                self.assertEqual(str(error.exception), f"{artifact}: not an ELF file")


class SysrootVerificationTests(unittest.TestCase):
    def test_reports_exact_loader_and_readelf_metadata(self) -> None:
        for description in (X86, ARM):
            with self.subTest(target=description.triple), workspace() as directory:
                root = directory / "target sysroot"
                toolchain = directory / "locked toolchain"
                loader = root / description.musl_loader.removeprefix("/")
                loader.parent.mkdir(parents=True)
                loader.write_bytes(elf_header(description.elf_machine))
                readelf = str(toolchain / "bin/llvm-readelf")
                soname = "libc.musl.so.1"
                dynamic = (
                    "Dynamic section:\n"
                    f" 0x000e (SONAME)   Library soname: [{soname}]\n"
                    " 0x0001 (NEEDED)   Shared library: [libother.so]\n"
                )
                comment = (
                    "String dump of section '.comment':\n"
                    "  [     0]  Toolchain build\n"
                    "  [     9]  Second compiler [build] metadata  \n"
                )

                with patch.object(subprocess, "run", side_effect=[
                    subprocess.CompletedProcess([], 0, stdout=dynamic, stderr=""),
                    subprocess.CompletedProcess([], 0, stdout=comment, stderr=""),
                ]) as run:
                    report = sysroot.verify(root, description, toolchain)
                self.assertEqual(report, {
                    "root": str(root),
                    "loader": str(loader),
                    "loader_sha256": file_sha256(loader),
                    "soname": soname,
                    "comment": ["Toolchain build", "Second compiler [build] metadata"],
                })
                self.assertEqual(run.call_args_list, [
                    call([readelf, "-d", str(loader)], capture_output=True, text=True, check=False, timeout=60),
                    call([readelf, "-p", ".comment", str(loader)], capture_output=True, text=True, check=False, timeout=60),
                ])

    def test_rejects_missing_loader_readelf_failure_and_missing_soname(self) -> None:
        with workspace() as directory:
            root = directory / "sysroot"
            loader = root / X86.musl_loader.removeprefix("/")
            with self.assertRaises(SysrootError) as missing:
                sysroot.verify(root, X86, directory / "toolchain")
            self.assertEqual(str(missing.exception), f"{loader}: missing loader")
            loader.parent.mkdir(parents=True)
            loader.write_bytes(elf_header(X86.elf_machine))
            for returncode, stdout, stderr, diagnostic in [
                (7, "", "  tool failed\n", f"llvm-readelf -d {loader}: tool failed"),
                (0, "Dynamic section contains an unrelated entry\n", "", f"{loader}: no SONAME"),
            ]:
                with self.subTest(returncode=returncode), patch.object(
                    subprocess, "run", return_value=subprocess.CompletedProcess([], returncode, stdout, stderr),
                ) as run, self.assertRaises(SysrootError) as failure:
                    sysroot.verify(root, X86, directory / "toolchain")
                self.assertEqual(str(failure.exception), diagnostic)
                run.assert_called_once()


class SysrootBuildTests(unittest.TestCase):
    def test_build_stages_headers_and_loader_from_locked_inputs(self) -> None:
        list_entries = Path.iterdir
        for description, prefix, cpu_count, jobs in (
            (X86, "musl-release/", 24, 8),
            (ARM, "", None, 1),
        ):
            with self.subTest(target=description.triple), workspace() as directory:
                toolchain = directory / "locked toolchain"
                runtime = toolchain / "lib/compiler-rt.a"
                runtime.parent.mkdir(parents=True)
                runtime.write_bytes(b"compiler runtime")
                work = directory / "scratch root" / "scratch"
                if prefix:
                    work.mkdir(parents=True)
                    (work / "stale").touch()
                destination = directory / "prepared" / "sysroot"
                source_root = work / "musl" / prefix
                loader_data = elf_header(description.elf_machine) + b"loader data"
                musl = archive(directory / "musl.tar.gz", [
                    (f"{prefix}configure", b"fixture configure", None),
                    (f"{prefix}lib/libc.so", loader_data, None),
                ])
                linux_headers = archive(directory / "headers.tar.gz", [
                    ("usr/include/linux/fs.h", b"Linux filesystem header", None),
                    ("usr/include/asm/unistd.h", b"Linux syscalls header", None),
                ])
                clang = str(toolchain / "bin/clang")
                soname = f"libc.musl-{description.machine}.so.1"
                loader = destination / description.musl_loader.removeprefix("/")
                expected_environment = {
                    "PATH": "/host/bin", "SYSROOT_FIXTURE": "retained",
                    "CC": f"{clang} --target={description.triple}",
                    "AR": str(toolchain / "bin/llvm-ar"),
                    "RANLIB": str(toolchain / "bin/llvm-ranlib"),
                    "NM": str(toolchain / "bin/llvm-nm"),
                    "LIBCC": str(runtime),
                }

                def run(command, *, cwd, env, scratch=work, staged=destination, loader_dir=loader.parent):
                    self.assertFalse((scratch / "stale").exists())
                    if "install-headers" in command:
                        include = staged / "usr/include"
                        include.mkdir(parents=True)
                        (include / "stdio.h").write_bytes(b"musl stdio header")
                        loader_dir.mkdir()

                def iterdir(path, source=work / "musl"):
                    entries = list_entries(path)
                    if path == source:
                        return iter(sorted(entries, key=Path.is_file))
                    return entries

                with patch.dict(os.environ, {"PATH": "/host/bin", "SYSROOT_FIXTURE": "retained"}, clear=True), \
                        patch.object(os, "cpu_count", return_value=cpu_count), \
                        patch.object(Path, "iterdir", autospec=True, side_effect=iterdir), \
                        patch.object(sysroot.shutil, "rmtree", wraps=sysroot.shutil.rmtree) as clean, \
                        patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(
                            [], 0, stdout=f" {runtime}\n", stderr="",
                        )) as probe, patch.object(sysroot, "_run", side_effect=run) as execute, \
                        patch.object(sysroot, "_soname", return_value=soname) as read_soname, \
                        patch.object(sysroot, "_comment", return_value=["clang fixture"]) as read_comment:
                    result = sysroot.build(musl, linux_headers, toolchain, description, destination, work)
                    self.assertEqual(result, destination)
                    probe.assert_called_once_with(
                        [clang, "-print-libgcc-file-name"],
                        capture_output=True, text=True, check=True, timeout=60,
                    )
                    self.assertEqual(execute.call_args_list, [
                        call([str(source_root / "configure"), f"--target={description.machine}", "--prefix=/usr"],
                             cwd=source_root, env=expected_environment),
                        call(["make", f"-j{jobs}", "install-headers", f"DESTDIR={destination}"],
                             cwd=source_root, env=expected_environment),
                        call(["make", f"-j{jobs}", "lib/libc.so", f"LDFLAGS=-Wl,-soname,{soname}"],
                             cwd=source_root, env=expected_environment),
                    ])
                    read_soname.assert_called_once_with(toolchain, loader)
                    read_comment.assert_called_once_with(toolchain, loader)
                    self.assertEqual(
                        [invocation for invocation in clean.call_args_list if invocation.args[0] == work],
                        [call(work, ignore_errors=True), call(work, ignore_errors=True)],
                    )

                    execute.reset_mock()
                    with self.assertRaises(SysrootError) as exists:
                        sysroot.build(musl, linux_headers, toolchain, description, destination, work)
                    self.assertEqual(str(exists.exception), f"{destination}: already exists")
                    execute.assert_not_called()

                self.assertEqual(loader.read_bytes(), loader_data)
                self.assertEqual(loader.stat().st_mode & 0o777, 0o755)
                include = destination / "usr/include"
                self.assertEqual((include / "stdio.h").read_bytes(), b"musl stdio header")
                self.assertEqual((include / "linux/fs.h").read_bytes(), b"Linux filesystem header")
                self.assertEqual((include / "asm/unistd.h").read_bytes(), b"Linux syscalls header")
                self.assertFalse(work.exists())

    def test_build_rejects_incomplete_inputs_and_incorrect_loader_provenance(self) -> None:
        with workspace() as directory:
            work = directory / "scratch"
            toolchain = directory / "toolchain"
            runtime = directory / "compiler-rt.a"
            runtime.write_bytes(b"runtime")
            expected_soname = "libc.musl-x86_64.so.1"
            musl = archive(directory / "musl.tar.gz", [
                ("musl/lib/libc.so", elf_header(X86.elf_machine), None),
            ])
            header_members: list[tuple[str, bytes | None, str | None]] = [
                ("usr/include/stdio.h", b"stdio", None),
                ("usr/include/linux/fs.h", b"fs", None),
                ("usr/include/asm/unistd.h", b"unistd", None),
            ]
            headers = archive(directory / "headers.tar.gz", header_members)
            no_include = archive(directory / "no-include.tar.gz", [("share/data", b"unused", None)])
            missing_header = archive(directory / "missing-header.tar.gz", header_members[:-1])
            missing_runtime = directory / "missing-compiler-rt.a"
            gcc_comment = ["clang fixture", "GCC: unexpected compiler"]
            common_comment = ["clang fixture"]
            for label, apk, libcc, soname, comments, diagnostic in [
                ("runtime", headers, missing_runtime, expected_soname, common_comment,
                 f"clang printed a missing compiler runtime: {missing_runtime}"),
                ("include", no_include, runtime, expected_soname, common_comment,
                 f"{no_include}: no usr/include tree"),
                ("header", missing_header, runtime, expected_soname, common_comment,
                 "{destination}: missing header asm/unistd.h"),
                ("soname", headers, runtime, "libc-other.so", common_comment,
                 "{loader}: SONAME 'libc-other.so' != 'libc.musl-x86_64.so.1'"),
                ("compiler", headers, runtime, expected_soname, gcc_comment,
                 "{loader}: GCC compiled into the loader: ['clang fixture', 'GCC: unexpected compiler']"),
                ("comment", headers, runtime, expected_soname, [],
                 "{loader}: missing .comment provenance"),
            ]:
                destination = directory / label
                loader = destination / X86.musl_loader.removeprefix("/")
                with self.subTest(case=label), patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 0, stdout=str(libcc), stderr="",
                )), patch.object(sysroot, "_run"), patch.object(sysroot, "_soname", return_value=soname), \
                        patch.object(sysroot, "_comment", return_value=comments), self.assertRaises(SysrootError) as error:
                    sysroot.build(musl, apk, toolchain, X86, destination, work)
                self.assertEqual(str(error.exception), diagnostic.format(destination=destination, loader=loader))

    def test_sysroot_command_preserves_recent_stdout_and_stderr_on_failure(self) -> None:
        command = ["make", "install-headers"]
        cwd = Path("/fixture/musl")
        env = {"CC": "/locked/clang"}
        stdout = "previous stdout\n" + "a" * 4000
        stderr = "previous stderr\n" + "b" * 4000
        with patch.object(subprocess, "run", side_effect=[
            subprocess.CompletedProcess(command, 0, stdout="", stderr=""),
            subprocess.CompletedProcess(command, 7, stdout=stdout, stderr=stderr),
        ]) as execute:
            sysroot._run(command, cwd=cwd, env=env)
            with self.assertRaises(SysrootError) as failed:
                sysroot._run(command, cwd=cwd, env=env)
        expected = call(command, cwd=cwd, env=env, capture_output=True, text=True, check=False, timeout=1800)
        self.assertEqual(execute.call_args_list, [expected, expected])
        self.assertEqual(str(failed.exception), "make install-headers failed (7):\n" + "a" * 4000 + "\n" + "b" * 4000)


class LinkTraceTests(unittest.TestCase):
    def test_trace_parses_absolute_inputs_and_archive_members(self) -> None:
        trace = "lld trace:\n\n  /locked/lib/crt1.o  \n /locked/lib/libc.a (entry(debug).o)\nrelative.o\n"
        self.assertEqual(sysroot.trace_paths(trace), ["/locked/lib/crt1.o", "/locked/lib/libc.a"])

    def test_each_admitted_input_keeps_validating_the_rest_of_the_trace(self) -> None:
        with workspace() as directory:
            toolchain = directory / "tc"
            sysroot_path = directory / "sysroot"
            work = directory / "work"
            foreign = directory / "foreign.o"
            loader = sysroot_path / X86.musl_loader.removeprefix("/")
            for admitted in (loader, toolchain / "lib/crt1.o", work / "probe.o"):
                with self.subTest(first=admitted), self.assertRaises(SysrootError) as error:
                    check_link_trace(f"{admitted}\n{foreign}\n", toolchain, sysroot_path, work, X86)
                self.assertEqual(str(error.exception), f"{foreign}: resolved outside the pinned toolchain")

    def test_link_trace_names_an_input_that_cannot_be_resolved(self) -> None:
        with workspace() as directory:
            unreadable = directory / "unreadable.o"
            resolve_path = Path.resolve
            cause = OSError("fixture resolution error")

            def resolve(path: Path) -> Path:
                if path == unreadable:
                    raise cause
                return resolve_path(path)

            with patch.object(Path, "resolve", autospec=True, side_effect=resolve), self.assertRaises(SysrootError) as error:
                check_link_trace(str(unreadable), directory / "tc", directory / "sysroot", directory / "work", X86)
            self.assertEqual(str(error.exception), f"cannot resolve link input {unreadable}: {cause}")
            self.assertIs(error.exception.__cause__, cause)

    def test_sysroot_object_fails(self) -> None:
        with workspace() as directory:
            toolchain = directory / "tc"
            sysroot = directory / "sysroot"
            work = directory / "work"
            for path in (toolchain, sysroot, work):
                path.mkdir()
            trace = f"{sysroot}/usr/lib/crt1.o\n{toolchain}/lib/musl/crti.o\n"
            with self.assertRaisesRegex(SysrootError, "resolved from the sysroot"):
                check_link_trace(trace, toolchain, sysroot, work, X86)

    def test_sysroot_loader_is_allowed(self) -> None:
        with workspace() as directory:
            toolchain = directory / "tc"
            sysroot = directory / "sysroot"
            work = directory / "work"
            for path in (toolchain, sysroot, work):
                path.mkdir()
            loader = sysroot / X86.musl_loader.lstrip("/")
            loader.parent.mkdir(parents=True)
            loader.write_bytes(b"")
            trace = f"{loader}\n{toolchain}/lib/musl/crti.o\n{work}/tmp.o\n"
            check_link_trace(trace, toolchain, sysroot, work, X86)

    def test_outside_input_fails(self) -> None:
        with workspace() as directory:
            toolchain = directory / "tc"
            sysroot = directory / "sysroot"
            work = directory / "work"
            for path in (toolchain, sysroot, work):
                path.mkdir()
            with self.assertRaisesRegex(SysrootError, "outside the pinned toolchain"):
                check_link_trace("/usr/lib/crt1.o\n", toolchain, sysroot, work, X86)


class OfflineTests(unittest.TestCase):
    def test_fetch_attempt_during_prepare_fails(self) -> None:
        with workspace() as directory:
            caches = []

            def cache_factory(path, *, offline=False):
                cache = Cache(directory / "cache", offline=offline)
                caches.append(cache)
                return cache

            item = Input(name="source", version="1", urls=("https://example.invalid/source",), sha256="a" * 64, role="source", target=X86.triple, size=4)

            def fetch_during_build(*args):
                caches[0].fetch(item)

            with patch.object(build, "BUILD_ROOT", directory / "build"), patch.object(build, "Cache", side_effect=cache_factory), patch.object(Cache, "require", return_value=directory / "input"), patch.object(build.toolchain, "install", return_value=directory / "tc"), patch.object(build.toolchain, "verify", return_value={}), patch.object(build.sysroot, "build", side_effect=fetch_during_build), contextlib.redirect_stderr(io.StringIO()) as error, self.assertRaises(SystemExit):
                build._prepare_inside(X86)
            self.assertIn("offline phase cannot fetch", error.getvalue())

    def test_offline_cache_refuses_fetch(self) -> None:
        with workspace() as directory:
            item = Input(
                name="source",
                version="1.0",
                urls=("https://example.invalid/source",),
                sha256="a" * 64,
                role="source",
                target="x86_64-unknown-linux-musl",
                size=4,
            )
            cache = Cache(directory / "cache", offline=True)
            with self.assertRaisesRegex(InputError, "offline phase cannot fetch"):
                cache.fetch(item)


class NetworkBoundaryTests(unittest.TestCase):
    def test_prepare_rejects_networked_container(self) -> None:
        with patch.object(sandbox, "in_container", return_value=True), patch.object(sandbox.socket, "if_nameindex", return_value=[(1, "lo"), (2, "eth0")]), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            build.main(["prepare", "--target", X86.triple, "--in-container"])

    def test_host_control_connects_and_container_connections_are_denied(self) -> None:
        probe = sandbox._probe

        def run(command, cwd, timeout):
            if command[0] == "docker":
                return subprocess.CompletedProcess(command, 0, "DENIED:101\n", "")
            return probe(command, cwd, timeout)

        with (
            workspace() as directory,
            patch.object(sandbox, "_host_gateway", return_value="172.17.0.1"),
            patch.object(sandbox, "docker_path", return_value="docker"),
            patch.object(sandbox, "_probe", side_effect=run) as invoke,
        ):
            workdir = directory / "fresh" / "network"
            result = sandbox.network_boundary_selftest("image", X86, workdir)
            port = invoke.call_args_list[0].args[0][-1]
            self.assertGreater(int(port), 1024)
            base = ["docker", "run", "--rm", "--network", "none", "--platform", X86.docker_platform,
                    "image", "python3", "-c", sandbox.PROBE]
            self.assertEqual(invoke.call_args_list, [
                call([sys.executable, "-c", sandbox.PROBE, "127.0.0.1", port], workdir, 15),
                call([*base, "172.17.0.1", port], workdir, 60),
                call([*base, "127.0.0.1", port], workdir, 60),
            ])
        self.assertEqual(result, {
            "probe": "TCP connect to a listener held by the controller",
            "listener": f"0.0.0.0:{port}",
            "host_gateway": "172.17.0.1",
            "host_returncode": 3,
            "host_output": "CONNECTED",
            "gateway_returncode": 0,
            "gateway_output": "DENIED:101",
            "loopback_returncode": 0,
            "loopback_output": "DENIED:101",
            "listener_received": ["cmake-build-network-probe"],
            "errors": [],
            "worker_stopped": True,
            "ok": True,
            "error": None,
        })

    def test_gateway_lookup_failure_closes_the_listener(self) -> None:
        failure = subprocess.TimeoutExpired(['docker', 'network', 'inspect'], 5)
        with sandbox.socket.socket() as listener, workspace() as directory:
            with (
                patch.object(sandbox.socket, 'socket', return_value=listener),
                patch.object(sandbox, '_host_gateway', side_effect=failure),
                patch.object(sandbox, '_probe') as probe,
                self.assertRaises(subprocess.TimeoutExpired) as captured,
            ):
                sandbox.network_boundary_selftest('image', X86, directory)
            self.assertIs(captured.exception, failure)
            self.assertEqual(listener.fileno(), -1)
            probe.assert_not_called()

    def test_worker_start_failure_closes_the_listener(self) -> None:
        with sandbox.socket.socket() as listener, workspace() as directory:
            with (
                patch.object(sandbox.socket, 'socket', return_value=listener),
                patch.object(sandbox, '_host_gateway', return_value='172.17.0.1'),
                patch.object(sandbox.threading.Thread, 'start', side_effect=RuntimeError('worker start failed')),
                patch.object(sandbox, '_probe') as probe,
                self.assertRaisesRegex(RuntimeError, '^worker start failed$'),
            ):
                sandbox.network_boundary_selftest('image', X86, directory)
            self.assertEqual(listener.fileno(), -1)
            probe.assert_not_called()

    def test_failed_host_probe_closes_listener_and_records_failure(self) -> None:
        with (
            workspace() as directory,
            patch.object(sandbox, "_host_gateway", return_value="172.17.0.1"),
            patch.object(sandbox, "_probe", side_effect=OSError("fixture probe error")) as invoke,
        ):
            report = sandbox.network_boundary_selftest("image", X86, directory)
        self.assertEqual(invoke.call_count, 1)
        for name in ("host", "gateway", "loopback"):
            self.assertIsNone(report[f"{name}_returncode"])
            self.assertIsNone(report[f"{name}_output"])
        self.assertEqual(report["listener_received"], [])
        self.assertEqual(report["worker_stopped"], True)
        self.assertEqual(report["ok"], False)
        self.assertEqual(report["error"], "fixture probe error")


    def test_probe_reports_bounded_output_and_worker_socket_failures(self) -> None:
        listener = Mock()
        listener.getsockname.return_value = ('0.0.0.0', 20000)
        delivered = Mock()
        delivered.recv.side_effect = [b'\xffa', b'b', b'']
        rejected = Mock()
        rejected.recv.side_effect = OSError('fixture receive error')
        listener.accept.side_effect = [
            TimeoutError('fixture idle interval'),
            (delivered, ('127.0.0.1', 20001)),
            (rejected, ('127.0.0.1', 20002)),
            OSError('fixture accept error'),
        ]
        worker = Mock()
        worker.is_alive.return_value = False

        def create_worker(*, target):
            worker.start.side_effect = target
            return worker

        host = subprocess.CompletedProcess([], 3, ' ' + 'H' * 130 + '\n', '')
        gateway = subprocess.CompletedProcess([], 0, ' DENIED:' + 'G' * 130 + '\n', '')
        loopback = subprocess.CompletedProcess([], 0, ' DENIED:' + 'L' * 130 + '\n', '')
        with (
            workspace() as directory,
            patch.object(sandbox.socket, 'socket', return_value=listener),
            patch.object(sandbox.threading, 'Thread', side_effect=create_worker),
            patch.object(sandbox, '_host_gateway', return_value='172.17.0.1'),
            patch.object(sandbox, 'docker_path', return_value='docker'),
            patch.object(sandbox, '_probe', side_effect=[host, gateway, loopback]),
        ):
            report = sandbox.network_boundary_selftest('image', X86, directory)
        self.assertEqual(report['listener_received'], ['\ufffdab'])
        self.assertEqual(report['errors'], ['fixture receive error', 'fixture accept error'])
        self.assertEqual(report['host_output'], 'H' * 120)
        self.assertEqual(report['gateway_output'], 'DENIED:' + 'G' * 113)
        self.assertEqual(report['loopback_output'], 'DENIED:' + 'L' * 113)
        self.assertEqual(report['worker_stopped'], True)
        self.assertEqual(report['ok'], False)
        self.assertIsNone(report['error'])
        listener.setsockopt.assert_called_once_with(sandbox.socket.SOL_SOCKET, sandbox.socket.SO_REUSEADDR, 1)
        listener.listen.assert_called_once_with(4)
        listener.settimeout.assert_called_once_with(0.2)
        listener.close.assert_called_once_with()
        worker.join.assert_called_once_with(timeout=3)
        delivered.settimeout.assert_called_once_with(3)
        self.assertEqual(delivered.recv.call_args_list, [call(64)] * 3)
        delivered.close.assert_called_once_with()
        rejected.close.assert_called_once_with()

    def test_reports_failure_when_the_listener_worker_has_not_stopped(self) -> None:
        probe = sandbox._probe

        class LingeringThread(sandbox.threading.Thread):
            def is_alive(self) -> bool:
                return True

        def run(command, cwd, timeout):
            if command[0] == "docker":
                return subprocess.CompletedProcess(command, 0, "DENIED:101\n", "")
            return probe(command, cwd, timeout)

        with (
            workspace() as directory,
            patch.object(sandbox, "_host_gateway", return_value="172.17.0.1"),
            patch.object(sandbox, "docker_path", return_value="docker"),
            patch.object(sandbox, "_probe", side_effect=run),
            patch.object(sandbox.threading, "Thread", LingeringThread),
        ):
            report = sandbox.network_boundary_selftest("image", X86, directory)
        self.assertEqual(report["host_returncode"], 3)
        self.assertEqual(report["listener_received"], ["cmake-build-network-probe"])
        self.assertEqual(report["worker_stopped"], False)
        self.assertEqual(report["ok"], False)


class ProvenanceTests(unittest.TestCase):
    def test_dynamic_trace_requires_sysroot_loader(self) -> None:
        fixture = runpy.run_path(str(Path(__file__).resolve().parents[1] / "fixtures/provenance/run.py"))
        with self.assertRaisesRegex(fixture["ProvenanceError"], "loader"):
            fixture["_check_dynamic_trace"]("/tc/lib/musl/Scrt1.o\n", Path("/tc"), Path("/sysroot"), Path("/work"), X86)

    def test_static_trace_requires_compiler_runtime(self) -> None:
        fixture = runpy.run_path(str(Path(__file__).resolve().parents[1] / "fixtures/provenance/run.py"))
        trace = "/tc/lib/libc++.a(a.o)\n/tc/lib/libunwind.a(a.o)\n/tc/lib/musl/libc.a(a.o)\n"
        with self.assertRaisesRegex(fixture["ProvenanceError"], "compiler-rt"):
            fixture["_check_static_trace"](trace, Path("/tc"), Path("/sysroot"), Path("/work"), X86)

    def test_interpreter_extracts_llvm_readelf_path(self) -> None:
        fixture = runpy.run_path(str(Path(__file__).resolve().parents[1] / "fixtures/provenance/run.py"))
        with workspace() as directory:
            binary = directory / "bin"
            binary.mkdir()
            readelf = binary / "llvm-readelf"
            readelf.write_text("#!/bin/sh\necho '      [Requesting program interpreter: /lib/ld-musl-x86_64.so.1]'\n")
            readelf.chmod(0o755)
            self.assertEqual(fixture["_interpreter"](directory, directory / "elf"), X86.musl_loader)


if __name__ == "__main__":
    unittest.main()
