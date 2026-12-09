#!/usr/bin/env python3
"""Check qualify-gateway.sh's gRPC requests against an OpenShell proto directory.

    git clone -q --depth 1 --branch v0.1.11-rhaiv.2 \
        https://github.com/opendatahub-io/openshell.git /tmp/openshell
    pip install grpcio-tools
    python3 scripts/oce/check_requests.py /tmp/openshell/proto

Runs the script with DRY_RUN=1, compiles the protos, and parses every request
body into its real request message. Unknown or misspelled fields fail.
"""
import importlib
import subprocess
import sys
import tempfile
from pathlib import Path

import grpc_tools
from google.protobuf import json_format
from grpc_tools import protoc

HERE = Path(__file__).resolve().parent


def compile_protos(proto_dir, out_dir):
    include = Path(grpc_tools.__file__).parent / "_proto"
    protos = sorted(str(p.name) for p in Path(proto_dir).glob("*.proto"))
    rc = protoc.main(["protoc", f"-I{proto_dir}", f"-I{include}", f"--python_out={out_dir}", *protos])
    if rc != 0:
        sys.exit(f"protoc failed with {rc}")


def dry_run_requests():
    env = {"DRY_RUN": "1", "RUNTIME_CLASS": "kata", "VAULT_ADDR": "https://vault.invalid:8200", "PATH": "/usr/bin:/bin:/usr/local/bin"}
    proc = subprocess.run(["bash", str(HERE / "qualify-gateway.sh")], env=env,
                          capture_output=True, text=True, check=False)
    lines = [l.split("\t", 2)[1:] for l in proc.stderr.splitlines() if l.startswith("RPC\t")]
    if not lines:
        sys.exit("dry run printed no requests:\n" + proc.stderr)
    return lines


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as out:
        compile_protos(sys.argv[1], out)
        sys.path.insert(0, out)
        pb = importlib.import_module("openshell_pb2")
        from google.protobuf import message_factory

        services = pb.DESCRIPTOR.services_by_name
        bad = 0
        for method, body in dry_run_requests():
            service, name = method.split("/")
            request_type = services[service].methods_by_name[name].input_type
            try:
                json_format.Parse(body, message_factory.GetMessageClass(request_type)())
                print(f"ok   {method}")
            except json_format.ParseError as err:
                bad += 1
                print(f"BAD  {method}: {err}")
        print(f"{bad} bad request(s)")
        sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
