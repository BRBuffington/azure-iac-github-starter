#!/usr/bin/env python3
"""Reject destructive runner-stack previews and validate visible network prefixes."""

import argparse
import ipaddress
import json
import re
import sys
from pathlib import Path

RG = r'/subscriptions/[^/]+/resourcegroups/[^/]+'
VNET = rf'{RG}/providers/microsoft\.network/virtualnetworks/[^/]+'
SUBNET = rf'{VNET}/subnets/[^/]+'
PREFIX = re.compile(r'(?:^|\.)addressprefix(?:es)?(?:\[|\.|$)')
ADDRESS_SPACE = re.compile(r'(?:^|\.)addressspace(?:\.|$)')
INLINE_SUBNETS = re.compile(r'(?:^|\.)subnets(?:\[|\.|$)')


def prefixes(node, selected=False, *, inline_subnets=False, vnet_prefix_only=False):
    if node is None:
        return
    if isinstance(node, dict):
        for key, value in node.items():
            key = key.lower()
            if not vnet_prefix_only and key in {'addressprefix', 'addressprefixes'}:
                yield from prefixes(value, True, inline_subnets=inline_subnets)
            elif key in {'properties', 'addressspace'} or (inline_subnets and key == 'subnets'):
                yield from prefixes(value, inline_subnets=inline_subnets,
                                    vnet_prefix_only=vnet_prefix_only and key != 'addressspace')
    elif isinstance(node, list):
        for value in node:
            yield from prefixes(value, selected, inline_subnets=inline_subnets, vnet_prefix_only=vnet_prefix_only)
    elif selected:
        yield node


def delta_prefixes(deltas, selected=False, *, inline_subnets=False, vnet_prefix_only=False):
    for item in deltas:
        path = item['path'].lower()
        if vnet_prefix_only and INLINE_SUBNETS.search(path):
            continue
        need_address_space = vnet_prefix_only and not ADDRESS_SPACE.search(path)
        on_prefix = not need_address_space and (selected or bool(PREFIX.search(path)))
        options = dict(inline_subnets=inline_subnets, vnet_prefix_only=need_address_space)
        yield from prefixes(item.get('after'), on_prefix, **options)
        yield from delta_prefixes(item.get('children') or [], on_prefix, **options)


def evaluate_whatif(raw, *, allow_owned_vnet=False, owned_rg_id='', approved_supernet=None, reserved_cidrs=()):
    try:
        payload = json.loads(raw)
        if payload.get('status', 'Succeeded') != 'Succeeded' or payload.get('error') or payload.get('diagnostics'):
            raise ValueError('ARM what-if did not produce a complete preview')
        if not isinstance(payload['changes'], list):
            raise ValueError('Expected a changes list')
        owned_rg_id = owned_rg_id.lower()
        approved = ipaddress.ip_network(approved_supernet) if approved_supernet else None
        reserved = tuple(map(ipaddress.ip_network, reserved_cidrs))
        violations, material = [], []
        unsupported = 0
        for change in payload['changes']:
            rid, kind = change['resourceId'], change['changeType']
            if not isinstance(rid, str) or not rid.startswith('/'):
                raise ValueError('Missing or invalid resource ID')
            if kind in {'NoChange', 'Ignore'}:
                continue
            material.append(dict(resourceId=rid, changeType=kind))
            rid_lower = rid.lower()
            is_vnet = bool(re.fullmatch(VNET, rid_lower))
            owns_vnet = is_vnet and allow_owned_vnet and owned_rg_id == rid_lower.split('/providers/', 1)[0]
            deltas = change.get('delta') or []

            def block(rule, **details):
                violations.append(dict(resourceId=rid, changeType=kind, rule=rule, **details))

            if kind == 'Unsupported':
                unsupported += 1
                block('unsupported_whatif_change')
            elif is_vnet and not owns_vnet:
                block('protected_parent_vnet')
            elif re.fullmatch(RG, rid_lower):
                tag_update = kind == 'Modify' and deltas and all(
                    re.match(r'^tags(?:\.|\[|$)', d['path'].lower()) for d in deltas
                )
                if rid_lower != owned_rg_id or not (kind == 'Create' or tag_update):
                    block('protected_resource_group')
            elif kind in {'Delete', 'Deploy'}:
                block('delete_or_unevaluated_change')
            elif kind not in {'Create', 'Modify'}:
                raise ValueError(f'Unexpected change type: {kind}')
            elif is_vnet or re.fullmatch(SUBNET, rid_lower):
                after = change.get('after')
                visible = set(prefixes(after, inline_subnets=is_vnet)) | set(delta_prefixes(deltas, inline_subnets=is_vnet))
                if (is_vnet or kind == 'Create' or visible) and approved is None:
                    block('missing_approved_supernet')
                if kind == 'Create':
                    if is_vnet and not (any(prefixes(after, vnet_prefix_only=True)) or
                                        any(delta_prefixes(deltas, vnet_prefix_only=True))):
                        block('missing_vnet_prefix')
                    elif not is_vnet and not visible:
                        block('missing_subnet_prefix')
                for value in sorted(visible):
                    cidr = ipaddress.ip_network(value)
                    if approved and (cidr.version != approved.version or not cidr.subnet_of(approved)):
                        block('cidr_outside_approved_supernet', cidr=value)
                    if any(cidr.overlaps(network) for network in reserved):
                        block('reserved_cidr_overlap', cidr=value)
        result = dict(unsupported_count=unsupported, material_changes=material, violations=violations)
        return dict(result, error='whatif_guard_blocked') if violations else dict(result, ok=True)
    except (AttributeError, KeyError, TypeError, ValueError) as exc:
        return dict(error='invalid_whatif_or_cidr_input', detail=str(exc))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path)
    parser.add_argument('--owned-rg-id', default='')
    parser.add_argument('--allow-owned-vnet', action='store_true')
    parser.add_argument('--approved-supernet')
    parser.add_argument('--reserved-cidrs-file', type=Path)
    flags = vars(parser.parse_args())
    try:
        source, path = flags.pop('input'), flags.pop('reserved_cidrs_file')
        text = path.read_text(encoding='utf-8-sig') if path else ''
        reserved = json.loads(text) if path and (path.suffix == '.json' or text.lstrip().startswith('[')) else [
            cidr for line in text.splitlines() if (cidr := line.partition('#')[0].strip())
        ]
        if not isinstance(reserved, list) or any(not isinstance(cidr, str) for cidr in reserved):
            raise ValueError('Expected a list of CIDR strings')
        result = evaluate_whatif(source.read_text(encoding='utf-8-sig') if source else sys.stdin.read(),
                                 reserved_cidrs=reserved, **flags)
    except (OSError, ValueError) as exc:
        result = dict(error='invalid_whatif_or_cidr_input', detail=str(exc))
    blocked = 'error' in result
    print(json.dumps(result, indent=2), file=sys.stderr if blocked else sys.stdout)
    return int(blocked)


if __name__ == '__main__':
    raise SystemExit(main())
