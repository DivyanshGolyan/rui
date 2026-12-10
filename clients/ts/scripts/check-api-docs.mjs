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

const DOCUMENTED = new Set([
	ts.SyntaxKind.FunctionDeclaration, ts.SyntaxKind.ClassDeclaration, ts.SyntaxKind.InterfaceDeclaration,
	ts.SyntaxKind.TypeAliasDeclaration, ts.SyntaxKind.EnumDeclaration, ts.SyntaxKind.ModuleDeclaration,
	ts.SyntaxKind.VariableStatement, ts.SyntaxKind.ExportDeclaration, ts.SyntaxKind.ExportAssignment,
	ts.SyntaxKind.PropertySignature, ts.SyntaxKind.MethodSignature, ts.SyntaxKind.CallSignature,
	ts.SyntaxKind.ConstructSignature, ts.SyntaxKind.IndexSignature, ts.SyntaxKind.PropertyDeclaration,
	ts.SyntaxKind.MethodDeclaration, ts.SyntaxKind.Constructor, ts.SyntaxKind.GetAccessor, ts.SyntaxKind.SetAccessor,
	ts.SyntaxKind.EnumMember, ts.SyntaxKind.PropertyAssignment, ts.SyntaxKind.ShorthandPropertyAssignment,
]);

const PASSES_API = new Set([
	ts.SyntaxKind.ObjectLiteralExpression, ts.SyntaxKind.ParenthesizedExpression, ts.SyntaxKind.AsExpression,
	ts.SyntaxKind.SatisfiesExpression, ts.SyntaxKind.ConditionalExpression, ts.SyntaxKind.TypeAssertionExpression,
	ts.SyntaxKind.NonNullExpression, ts.SyntaxKind.ClassExpression,
]);

function passesApi(expression, child) {
	if (ts.isArrowFunction(expression) || ts.isFunctionExpression(expression)) return child !== expression.body;
	return PASSES_API.has(expression.kind);
}

function onExportedApi(token) {
	let target = token;
	while (target.parent && !DOCUMENTED.has(target.kind) && target.parent.getStart() === token.getStart()) target = target.parent;
	if (!DOCUMENTED.has(target.kind)) return false;
	for (let at = target; at.parent; at = at.parent) {
		if (ts.isSourceFile(at.parent)) return exported(at);
		if (ts.isModuleBlock(at.parent) && !exported(at) && !(at.parent.flags & ts.NodeFlags.Ambient)) return false;
		if (ts.isBlock(at.parent) || ts.isExpression(at.parent) && !passesApi(at.parent, at)) return false;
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
			failures.push(`${relative(".", path)}:${line}: a /** */ doc in src must sit directly above an exported declaration or one of its members; write a constraint note with //`);
		}
	}
	return failures;
}
