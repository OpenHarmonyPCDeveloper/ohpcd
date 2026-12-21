#!/usr/bin/env python3
"""接口文档的数量核对：录下来的原文 + 内核的补充文件 + 各个功能包登记的部分 → 给出的文档有多少路径、操作、数据结构。

背景：控制面的 /openapi.json 给的不是 static/openapi.json 本身，而是它与内核的补充文件 static/openapi-go.json、
各个功能包登记的那一部分合并之后的文档（合并规则见内核仓库的 control/api/openapi_overlay.go）。功能包登记的部分有两份：
持续集成功能包（ohpcd-ci/internal/ciapi/static/openapi-ci.json），以及只有带 AI 的构建才登记的 AI 功能包
（ohpcd-ai/internal/control/aifeature/openapi.json）。这个脚本只读这几份文件、按同样的规矩算出合并后的三个数，
并列出合并后比原文多出来的「方法 + 路径」。

用法（在本仓库里运行；不联网、不改任何文件。内核、持续集成功能包、AI 功能包的仓库与本仓库放在同一个上级目录下）：
    python -I scripts/openapi_doc_counts.py                      # 公开的构建：内核 + 持续集成功能包
    python -I scripts/openapi_doc_counts.py --with-ai            # 带 AI 的构建：再加上 AI 功能包登记的那一部分
    python -I scripts/openapi_doc_counts.py --merged 某处.json     # 再拿一份实际的合并结果来比：例如部署环境里
                                                                # GET /openapi.json 存下来的文件，或者从进程里
                                                                # 导出的文档。数量与清单对不上时逐项列出来
"""
import argparse
import json
import sys
from pathlib import Path

HTTP_METHODS = ("get", "put", "post", "delete", "options", "head", "patch", "trace")
ROOT = Path(__file__).resolve().parent.parent
SIBLINGS = ROOT.parent
KERNEL_PARTS = [SIBLINGS / "ohpcd-kernel" / "control" / "api" / "static" / "openapi.json",
                SIBLINGS / "ohpcd-kernel" / "control" / "api" / "static" / "openapi-go.json"]
CI_PART = SIBLINGS / "ohpcd-ci" / "internal" / "ciapi" / "static" / "openapi-ci.json"
AI_PART = SIBLINGS / "ohpcd-ai" / "internal" / "control" / "aifeature" / "openapi.json"


def feature_parts(with_ai):
    """功能包登记的部分，按登记的先后：先是持续集成功能包，带 AI 的构建再加上 AI 功能包。"""
    parts = [CI_PART]
    if with_ai:
        parts.append(AI_PART)
    return parts


def no_duplicates(pairs):
    """读 JSON：同一个对象里出现重复的键就报错（解析器缺省会悄悄留下后一个）。"""
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("JSON 里有重复的键：%r" % key)
        out[key] = value
    return out


def load(path, supplement=False):
    """读一份文档。supplement：这一份是补充的部分（录下来的原文与实际的合并结果之外的都是），顶层只能有 paths 与 components。"""
    with open(path, "r", encoding="utf-8") as f:
        doc = json.load(f, object_pairs_hook=no_duplicates)
    if not isinstance(doc, dict):
        raise ValueError("%s：顶层不是 JSON 对象" % path)
    if supplement:
        for key in doc:
            if key not in ("paths", "components"):
                raise ValueError("%s：顶层只能有 paths 与 components，多出 %r" % (path, key))
    paths = doc.get("paths", {})
    if not isinstance(paths, dict):
        raise ValueError("%s：paths 不是 JSON 对象" % path)
    for name, item in paths.items():
        if not isinstance(item, dict):
            raise ValueError("%s：路径 %s 的条目不是 JSON 对象" % (path, name))
        for method in item:
            if method not in HTTP_METHODS:
                raise ValueError("%s：路径 %s 的条目里有不是 HTTP 方法的键 %r" % (path, name, method))
    schemas = doc.get("components", {}).get("schemas", {})
    if not isinstance(schemas, dict):
        raise ValueError("%s：components.schemas 不是 JSON 对象" % path)
    return doc


def merge(parts):
    """按合并规矩把几份文档并成一份（数据上；键的次序同合并函数：第一份的在前，新加的按各份的次序排在后面）。"""
    merged = json.loads(json.dumps(parts[0]))  # 复制一份，不改读进来的原文
    for part in parts[1:]:
        schemas = merged.setdefault("components", {}).setdefault("schemas", {})
        for name, schema in part.get("components", {}).get("schemas", {}).items():
            if name not in schemas:
                schemas[name] = schema
            else:
                schemas[name].setdefault("properties", {}).update(
                    {k: v for k, v in schema.get("properties", {}).items()
                     if k not in schemas[name].get("properties", {})})
        for path, item in part.get("paths", {}).items():
            target = merged["paths"].setdefault(path, {})
            for method, op in item.items():
                if method not in target:
                    target[method] = op
                    continue
                base = target[method]
                have = {(p.get("in"), p.get("name")) for p in base.get("parameters", []) if isinstance(p, dict)}
                for p in op.get("parameters", []):
                    if (p.get("in"), p.get("name")) not in have:
                        base.setdefault("parameters", []).append(p)
                base.setdefault("responses", {}).update(op.get("responses", {}))
    return merged


def operations(doc):
    """「方法 + 路径」清单，按文档里的次序（路径的次序，同一路径里方法的次序）。"""
    return ["%s %s" % (method.upper(), path) for path, item in doc["paths"].items() for method in item]


def schema_names(doc):
    return list(doc.get("components", {}).get("schemas", {}))


def counts(doc):
    return len(doc["paths"]), len(operations(doc)), len(schema_names(doc))


def changed_operations(recorded, merged, parts):
    """原文里已经有、后面的几份（parts）又写了的操作：追加了哪些查询参数，加入或替换了哪些应答。"""
    written = {(path, method) for part in parts for path, item in part.get("paths", {}).items() for method in item}
    out = []
    for path, item in merged["paths"].items():
        for method, op in item.items():
            if (path, method) not in written or path not in recorded["paths"] or method not in recorded["paths"][path]:
                continue
            base = recorded["paths"][path][method]
            have = {(p.get("in"), p.get("name")) for p in base.get("parameters", []) if isinstance(p, dict)}
            params = [p["name"] for p in op.get("parameters", []) if (p.get("in"), p.get("name")) not in have]
            base_responses = base.get("responses", {})
            added = [c for c in op.get("responses", {}) if c not in base_responses]
            replaced = [c for c in op.get("responses", {}) if c in base_responses]
            out.append(("%s %s" % (method.upper(), path), params, added, replaced))
    return out


def main():
    parser = argparse.ArgumentParser(description="接口文档（录下来的原文 + 内核的补充文件 + 功能包登记的部分）的数量核对")
    parser.add_argument("--merged", help="一份实际的合并结果（JSON 文件），拿来与从几份文件算出来的比")
    parser.add_argument("--with-ai", action="store_true", help="按带 AI 的构建算：再加上 AI 功能包登记的那一部分")
    args = parser.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except (AttributeError, ValueError):
        pass

    part_paths = list(KERNEL_PARTS) + feature_parts(args.with_ai)
    docs = [load(p, supplement=n > 0) for n, p in enumerate(part_paths)]
    recorded, docs = docs[0], docs[1:]
    merged = merge([recorded] + docs)
    merged_ops = operations(merged)
    recorded_ops = operations(recorded)
    new_ops = [op for op in merged_ops if op not in set(recorded_ops)]

    print("录下来的原文（static/openapi.json）：路径 %d、操作 %d、数据结构 %d" % counts(recorded))
    for path, doc in zip(part_paths[1:], docs):
        print("%s：路径 %d、操作 %d、数据结构 %d" % ((path.relative_to(SIBLINGS).as_posix(),) + counts(doc)))
    print("合并后：路径 %d、操作 %d、数据结构 %d" % counts(merged))
    print()
    print("合并后比原文多出来的「方法 + 路径」，共 %d 条（按文档里的次序）：" % len(new_ops))
    for op in new_ops:
        print("  " + op)
    print()
    changed = changed_operations(recorded, merged, docs)
    print("原文里已有、后面的部分改了的操作，共 %d 条：" % len(changed))
    for op, params, added, replaced in changed:
        detail = []
        if params:
            detail.append("追加查询参数 " + "、".join(params))
        if added:
            detail.append("加入应答 " + "、".join(added))
        if replaced:
            detail.append("改写应答 " + "、".join(replaced))
        print("  %s：%s" % (op, "；".join(detail) or "（没有变化）"))

    if args.merged:
        actual = load(args.merged)
        actual_ops = operations(actual)
        actual_counts = counts(actual)
        want_schemas = schema_names(merged)
        print()
        if actual_counts == counts(merged) and actual_ops == merged_ops and schema_names(actual) == want_schemas:
            print("与实际的合并结果一致：%s（路径 %d、操作 %d、数据结构 %d）" % ((args.merged,) + actual_counts))
            return 0
        print("与实际的合并结果不一致：%s（路径 %d、操作 %d、数据结构 %d）" % ((args.merged,) + actual_counts))
        if actual_counts == counts(merged) and set(actual_ops) == set(merged_ops) and set(schema_names(actual)) == set(want_schemas):
            print("  接口与数据结构都相同，只是次序不同（合并的次序是：录下来的原文、内核的补充文件、功能包登记的部分）")
            return 1
        for op in [o for o in merged_ops if o not in set(actual_ops)]:
            print("  实际结果里缺少：" + op)
        for op in [o for o in actual_ops if o not in set(merged_ops)]:
            print("  实际结果里多出：" + op)
        for name in [s for s in want_schemas if s not in set(schema_names(actual))]:
            print("  实际结果里缺少数据结构：" + name)
        for name in [s for s in schema_names(actual) if s not in set(want_schemas)]:
            print("  实际结果里多出数据结构：" + name)
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError) as exc:
        print("接口文档数量核对失败：%s" % exc, file=sys.stderr)
        sys.exit(2)
