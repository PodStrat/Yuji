"""Bounded diagnostics and conservative edits for new scripts in the offline interpreter."""

import ast
import os
import sys


def fail(status, error=None, line=0):
    """Only the numeric status and a source line may cross the process boundary."""
    if isinstance(error, SyntaxError):
        line = error.lineno or 0
    elif error is not None:
        frame = error.__traceback__
        while frame:
            if frame.tb_frame.f_code.co_filename == "<task>":
                line = frame.tb_lineno
            frame = frame.tb_next
    # Bytes 0..3 are reserved for progress. No traceback, exception text or file data.
    if 0 < line <= 24000:
        os.pwrite(1, line.to_bytes(4, "big"), 4)
    sys.exit(status)


class _ReportResult(ast.NodeTransformer):
    """Cover early returns and try blocks without changing nested functions."""

    changed = False

    def visit_FunctionDef(self, node):
        return node

    visit_AsyncFunctionDef = visit_ClassDef = visit_FunctionDef

    def visit_Return(self, node):
        if node.value is None:
            return node
        finish = ast.parse("__yuji_result = None\nprogress(1, 1)\nreturn __yuji_result").body
        finish[0].value = node.value
        self.changed = True
        return finish


class _AssignPureImageOps(ast.NodeTransformer):
    """Assign bare pure image transform calls back to their first variable argument."""

    changed = False

    def __init__(self, shadowed):
        self.shadowed = shadowed

    def visit_Expr(self, node):
        call = node.value
        if (isinstance(call, ast.Call) and isinstance(call.func, ast.Name)
                and call.func.id in ("resize_image", "flatten_image")
                and call.func.id not in self.shadowed
                and call.args and isinstance(call.args[0], ast.Name)):
            self.changed = True
            return ast.copy_location(
                ast.Assign(
                    targets=[ast.Name(id=call.args[0].id, ctx=ast.Store())],
                    value=call,
                ),
                node,
            )
        return node


_YUJI_OPS = frozenset((
    "open_image",
    "flatten_image",
    "resize_image",
    "save_image",
    "stack_images",
    "decode_text",
    "read_csv",
    "write_csv",
    "merge_pdfs",
    "write_xlsx",
))


def repair(source, tree):
    """Called without input files, before executing any generated code."""
    bindings = set()
    used = set()
    progress_imports = set()
    ops_imports = set()
    shadowed_image = False
    for node in ast.walk(tree):
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            for item in node.names:
                if item.name == "*":
                    return source
                if (isinstance(node, ast.ImportFrom) and node.module == "yuji_progress"
                        and not node.level and not item.asname and item.name in ("progress", "track")):
                    if node in tree.body:
                        progress_imports.add(item.name)
                elif (isinstance(node, ast.ImportFrom) and node.module == "yuji_ops"
                        and not node.level and not item.asname and item.name in _YUJI_OPS):
                    if node in tree.body:
                        ops_imports.add(item.name)
                else:
                    bound = item.asname or item.name.split(".")[0]
                    bindings.add(bound)
                    if bound == "Image" and not (
                            isinstance(node, ast.ImportFrom) and node.module == "PIL"
                            and item.name == "Image" and not item.asname):
                        shadowed_image = True
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            bindings.add(node.name)
            if node.name == "Image":
                shadowed_image = True
        elif isinstance(node, ast.arg):
            bindings.add(node.arg)
            if node.arg == "Image":
                shadowed_image = True
        elif isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
            bindings.add(node.id)
            if node.id == "Image":
                shadowed_image = True
        elif isinstance(node, ast.ExceptHandler) and node.name:
            bindings.add(node.name)
            if node.name == "Image":
                shadowed_image = True
        elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
            used.add(node.value.id)

    changed = False
    helpers = {"progress", "track"} - bindings
    called = set()
    for node in ast.walk(tree):
        # A blanket rejection hides the error that the next attempt needs. Preserve specific
        # exception handlers and genuine fallbacks, including intentionally empty filter results.
        if (isinstance(node, ast.ExceptHandler) and len(node.body) == 1
                and (node.type is None or isinstance(node.type, ast.Name) and node.type.id == "Exception")
                and isinstance(node.body[0], ast.Return) and isinstance(node.body[0].value, ast.Constant)
                and node.body[0].value.value in ("UNSUPPORTED", b"UNSUPPORTED")):
            node.body = [ast.Raise()]
            changed = True
        if (not shadowed_image and isinstance(node, ast.Attribute) and node.attr == "ANTIALIAS"
                and isinstance(node.value, ast.Name) and node.value.id == "Image"):
            node.value = ast.Attribute(
                value=ast.Name(id="Image", ctx=ast.Load()),
                attr="Resampling",
                ctx=ast.Load(),
            )
            node.attr = "LANCZOS"
            changed = True
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr == "save"):
            if (len(node.args) >= 2 and isinstance(node.args[1], ast.Constant)
                    and isinstance(node.args[1].value, str)
                    and node.args[1].value.strip().upper() == "JPG"):
                node.args[1] = ast.Constant(value="JPEG")
                changed = True
            for kw in node.keywords:
                if (kw.arg == "format" and isinstance(kw.value, ast.Constant)
                        and isinstance(kw.value.value, str)
                        and kw.value.value.strip().upper() == "JPG"):
                    kw.value = ast.Constant(value="JPEG")
                    changed = True
        if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Name):
            continue
        name = node.func.id
        called.add(name)
        if name not in helpers or len(node.args) != (1 if name == "track" else 2):
            continue
        # Never remove an expression, a dynamic keyword, or an argument to a different function.
        optional = {"desc", "description", "unit", "label"}
        if name == "track":
            optional.add("total")
        keep = [kw for kw in node.keywords
                if not (kw.arg in optional and isinstance(kw.value, ast.Constant))]
        if len(keep) != len(node.keywords):
            node.keywords = keep
            changed = True

    missing = used - bindings
    imports = ["import " + name for name in sorted(missing & {"io", "csv", "json", "re", "math", "yuji_ops"})]
    pillow = sorted(missing & {"Image", "ImageOps", "ImageDraw", "ImageFont", "ImageFilter", "ImageEnhance"})
    if pillow:
        imports.append("from PIL import " + ", ".join(pillow))
    # For a one-step transform, report completion only after evaluating the result.
    # Never mask a broken existing progress loop or evaluate the return expression twice.
    entries = [node for node in tree.body if isinstance(node, ast.FunctionDef)
               and node.name in ("process", "process_many")]
    if (len(entries) == 1 and not called & {"track", "progress"}
            and "progress" not in bindings and "__yuji_result" not in source):
        report = _ReportResult()
        report.generic_visit(entries[0])
        if report.changed:
            called.add("progress")
            changed = True
    for name in sorted((called & {"progress", "track"}) - bindings - progress_imports):
        imports.append("from yuji_progress import " + name)
    missing_ops = sorted((called & _YUJI_OPS) - bindings - ops_imports)
    if missing_ops:
        imports.append("from yuji_ops import " + ", ".join(missing_ops))
    assign_ops = _AssignPureImageOps(bindings)
    tree = assign_ops.visit(tree)
    if assign_ops.changed:
        changed = True
    if not changed and not imports:
        return source
    # Keep the declared format and any future imports. Reparse and validate this exact program again.
    index = max((i + 1 for i, stmt in enumerate(tree.body)
                 if isinstance(stmt, ast.ImportFrom) and stmt.module == "__future__"), default=0)
    tree.body[index:index] = ast.parse("\n".join(imports)).body
    return source.split("\n", 1)[0] + "\n" + ast.unparse(tree)
