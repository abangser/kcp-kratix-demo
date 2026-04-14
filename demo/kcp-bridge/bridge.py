#!/usr/bin/env python3

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time


BRIDGE_LABEL_KEY = "demo.kcp.kratix.io/bridge"
BRIDGE_LABEL_VALUE = "step-4"
WORKSPACE_ANNOTATION = "demo.kcp.kratix.io/source-workspace"
SOURCE_NAME_ANNOTATION = "demo.kcp.kratix.io/source-name"
SOURCE_NAMESPACE_ANNOTATION = "demo.kcp.kratix.io/source-namespace"
SOURCE_UID_ANNOTATION = "demo.kcp.kratix.io/source-uid"
SOURCE_RESOURCE_VERSION_ANNOTATION = "demo.kcp.kratix.io/source-resource-version"
MIRRORED_NAME_HASH_LENGTH = 10
MAX_KUBERNETES_NAME_LENGTH = 253


def parse_args():
    parser = argparse.ArgumentParser(
        description=(
            "Mirror Promise resources from a KCP tenant workspace into the Kratix "
            "platform cluster so existing resource workflows can reconcile them."
        )
    )
    parser.add_argument(
        "--source-context",
        default=os.environ.get("KCP_CONTEXT"),
        help="kubectl context for the KCP tenant workspace",
    )
    parser.add_argument(
        "--source-kubeconfig",
        default=os.environ.get("KCP_KUBECONFIG"),
        help="optional kubeconfig path for the KCP tenant workspace",
    )
    parser.add_argument(
        "--destination-context",
        default=os.environ.get("PLATFORM_CONTEXT"),
        help="optional kubectl context for the Kratix platform cluster",
    )
    parser.add_argument(
        "--destination-kubeconfig",
        default=os.environ.get("PLATFORM_KUBECONFIG"),
        help="optional kubeconfig path for the Kratix platform cluster",
    )
    parser.add_argument(
        "--workspace",
        default=os.environ.get("KCP_WORKSPACE", "root:kcp-demo-tenant"),
        help="KCP workspace path recorded on mirrored resources",
    )
    parser.add_argument(
        "--namespace",
        default=os.environ.get("KCP_RESOURCE_NAMESPACE", "default"),
        help="namespace to watch in KCP and reconcile into on the platform cluster",
    )
    parser.add_argument(
        "--resource",
        default=os.environ.get("KCP_RESOURCE", "postgreses.demo.kcp.kratix.io"),
        help="fully qualified resource name to watch",
    )
    parser.add_argument(
        "--poll-interval",
        type=int,
        default=int(os.environ.get("BRIDGE_POLL_INTERVAL", "5")),
        help="seconds between sync loops when running continuously",
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="run one sync pass and exit",
    )
    args = parser.parse_args()

    if not args.source_context and not args.source_kubeconfig:
        parser.error("--source-context or --source-kubeconfig is required")

    return args


def build_kubectl_command(kubeconfig, context, args):
    command = ["kubectl"]
    if kubeconfig:
        command.extend(["--kubeconfig", kubeconfig])
    if context:
        command.extend(["--context", context])
    command.extend(args)
    return command


def run_kubectl(kubeconfig, context, args, stdin=None):
    command = build_kubectl_command(kubeconfig, context, args)
    result = subprocess.run(
        command,
        input=stdin,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or "kubectl command failed")
    return result.stdout


def list_resources(kubeconfig, context, resource, namespace):
    output = run_kubectl(
        kubeconfig,
        context,
        ["-n", namespace, "get", resource, "-o", "json"],
    )
    return json.loads(output).get("items", [])


def list_managed_resources(kubeconfig, context, resource, namespace):
    output = run_kubectl(
        kubeconfig,
        context,
        [
            "-n",
            namespace,
            "get",
            resource,
            "-l",
            f"{BRIDGE_LABEL_KEY}={BRIDGE_LABEL_VALUE}",
            "-o",
            "json",
        ],
    )
    return json.loads(output).get("items", [])


def get_resource(kubeconfig, context, resource, namespace, name):
    output = run_kubectl(
        kubeconfig,
        context,
        ["-n", namespace, "get", resource, name, "-o", "json"],
    )
    return json.loads(output)


def slugify_name(value):
    slug = re.sub(r"[^a-z0-9.-]+", "-", value.lower()).strip("-.")
    slug = re.sub(r"-{2,}", "-", slug)
    return slug or "workspace"


def build_mirrored_name(source_name, workspace):
    workspace_slug = slugify_name(workspace.replace(":", "-"))
    workspace_hash = hashlib.sha256(workspace.encode("utf-8")).hexdigest()[
        :MIRRORED_NAME_HASH_LENGTH
    ]
    suffix = f"--{workspace_slug}-{workspace_hash}"
    max_source_length = MAX_KUBERNETES_NAME_LENGTH - len(suffix)
    truncated_source_name = source_name[:max_source_length].rstrip("-.") or "resource"
    return f"{truncated_source_name}{suffix}"


def build_manifest(source, workspace, namespace):
    metadata = source.get("metadata", {})
    mirrored_name = build_mirrored_name(metadata["name"], workspace)
    labels = dict(metadata.get("labels", {}))
    labels[BRIDGE_LABEL_KEY] = BRIDGE_LABEL_VALUE

    annotations = dict(metadata.get("annotations", {}))
    annotations[WORKSPACE_ANNOTATION] = workspace
    annotations[SOURCE_NAME_ANNOTATION] = metadata["name"]
    annotations[SOURCE_NAMESPACE_ANNOTATION] = metadata.get("namespace", namespace)
    annotations[SOURCE_UID_ANNOTATION] = metadata.get("uid", "")
    annotations[SOURCE_RESOURCE_VERSION_ANNOTATION] = metadata.get("resourceVersion", "")

    return {
        "apiVersion": source["apiVersion"],
        "kind": source["kind"],
        "metadata": {
            "name": mirrored_name,
            "namespace": namespace,
            "labels": labels,
            "annotations": annotations,
        },
        "spec": source.get("spec", {}),
    }


def apply_manifest(kubeconfig, context, manifest):
    rendered = json.dumps(manifest)
    run_kubectl(
        kubeconfig,
        context,
        [
            "apply",
            "--server-side",
            "--field-manager",
            "kcp-kratix-bridge",
            "-f",
            "-",
        ],
        stdin=rendered,
    )


def delete_resource(kubeconfig, context, resource, namespace, name):
    run_kubectl(
        kubeconfig,
        context,
        ["-n", namespace, "delete", resource, name, "--ignore-not-found"],
    )


def build_source_status(source, mirrored):
    mirrored_status = mirrored.get("status", {})
    return {
        "status": {
            "observedGeneration": source.get("metadata", {}).get("generation", 1),
            "kratix": {
                "workspace": source.get("metadata", {})
                .get("annotations", {})
                .get(WORKSPACE_ANNOTATION, ""),
                "mirroredName": mirrored.get("metadata", {}).get("name", ""),
                "mirroredNamespace": mirrored.get("metadata", {}).get("namespace", ""),
                "message": mirrored_status.get("message", ""),
                "instanceName": mirrored_status.get("instanceName", ""),
                "storage": mirrored_status.get("storage", ""),
                "version": mirrored_status.get("version", ""),
                "ready": bool(mirrored_status.get("instanceName")),
            },
        }
    }


def patch_source_status(kubeconfig, context, resource, namespace, name, status):
    run_kubectl(
        kubeconfig,
        context,
        [
            "-n",
            namespace,
            "patch",
            resource,
            name,
            "--subresource=status",
            "--type=merge",
            "-p",
            json.dumps(status),
        ],
    )


def sync_once(args):
    source_items = list_resources(
        args.source_kubeconfig, args.source_context, args.resource, args.namespace
    )
    mirrored_names = set()

    for item in source_items:
        mirrored_name = build_mirrored_name(item["metadata"]["name"], args.workspace)
        mirrored_names.add(mirrored_name)
        manifest = build_manifest(item, args.workspace, args.namespace)
        apply_manifest(args.destination_kubeconfig, args.destination_context, manifest)
        mirrored = get_resource(
            args.destination_kubeconfig,
            args.destination_context,
            args.resource,
            args.namespace,
            mirrored_name,
        )
        patch_source_status(
            args.source_kubeconfig,
            args.source_context,
            args.resource,
            args.namespace,
            item["metadata"]["name"],
            build_source_status(item, mirrored),
        )
        print(f"applied {item['metadata']['name']} as {mirrored_name}")

    managed_items = list_managed_resources(
        args.destination_kubeconfig,
        args.destination_context,
        args.resource,
        args.namespace,
    )
    for item in managed_items:
        annotations = item.get("metadata", {}).get("annotations", {})
        if annotations.get(WORKSPACE_ANNOTATION) != args.workspace:
            continue
        if item["metadata"]["name"] not in mirrored_names:
            delete_resource(
                args.destination_kubeconfig,
                args.destination_context,
                args.resource,
                args.namespace,
                item["metadata"]["name"],
            )
            print(f"deleted {item['metadata']['name']}")


def main():
    args = parse_args()

    while True:
        try:
            sync_once(args)
        except Exception as error:
            print(f"bridge sync failed: {error}", file=sys.stderr)
            if args.once:
                return 1
        if args.once:
            return 0
        time.sleep(args.poll_interval)


if __name__ == "__main__":
    raise SystemExit(main())
