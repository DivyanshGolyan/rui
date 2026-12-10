import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import ts from "typescript";

export function strayDocs(fileName, text) {
	const source = ts.createSourceFile(fileName, text, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
	const stray = [];
	const visit = (node) => {
		const children = node.getChildren(source).filter((child) => !ts.isJSDoc(child));
		if (children.length) return children.forEach(visit);
		if (onExportedApi(node)) return;
		const trivia = text.slice(node.getFullStart(), node.getStart(source));
		const scanner = ts.createScanner(ts.ScriptTarget.Latest, false, ts.LanguageVariant.Standard, trivia);
		for (let kind = scanner.scan(); kind !== ts.SyntaxKind.EndOfFileToken; kind = scanner.scan()) {
			const comment = trivia.slice(scanner.getTokenStart(), scanner.getTokenEnd());
			if (kind === ts.SyntaxKind.MultiLineCommentTrivia && comment.startsWith("/**") && comment !== "/**/") {
				stray.push(source.getLineAndCharacterOfPosition(node.getFullStart() + scanner.getTokenStart()).line + 1);
			}
		}
	};
	visit(source);
	return stray;
}

function onExportedApi(node) {
	for (let at = node; at.parent; at = at.parent) {
		if (ts.isBlock(at)) return false;
		if (ts.isSourceFile(at.parent)) return exported(at);
	}
	return false;
}

function exported(statement) {
	return ts.isExportAssignment(statement) || ts.isExportDeclaration(statement) ||
		(ts.canHaveModifiers(statement) && (ts.getModifiers(statement) ?? []).some((modifier) => modifier.kind === ts.SyntaxKind.ExportKeyword));
}

function sources(directory) {
	return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
		const path = join(directory, entry.name);
		return entry.isDirectory() ? sources(path) : path.endsWith(".ts") ? [path] : [];
	});
}

export function checkApiDocs(root = "src") {
	const failures = [];
	for (const path of sources(root)) {
		for (const line of strayDocs(path, readFileSync(path, "utf8"))) {
			failures.push(`${relative(".", path)}:${line}: a /** */ doc in src must document an exported declaration or one of its members`);
		}
	}
	return failures;
}
