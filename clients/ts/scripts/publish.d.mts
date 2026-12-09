export interface Manifest {
	file: string;
	name: string;
	dependencies: Record<string, string>;
}

export declare function publicationOrder<M extends Manifest>(manifests: M[], release: string): M[];
