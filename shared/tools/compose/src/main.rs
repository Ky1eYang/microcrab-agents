//! Minimal WebAssembly Component Model static composer for MicroCrab Agents.
//! Composes one auxiliary Component (for example `net-transport` or `process`)
//! into a stackful Agent Component while preserving Component Model Async
//! types, `use` type imports, streams/futures, and optional `mutation` exports.
use std::{borrow::Cow, collections::HashMap, env, fs, process};
use wasm_encoder::{
    Alias, Component, ComponentAliasSection, ComponentExportKind, ComponentExportSection,
    ComponentInstanceSection, ComponentSection, ComponentSectionId, CustomSection, RawSection,
};
use wasmparser::{
    ComponentAlias, ComponentExternalKind, ComponentTypeRef as ParserTypeRef, Parser, Payload,
};

struct OuterShell {
    prefix_sections: Vec<(u8, Vec<u8>)>,
    instances: HashMap<String, u32>,
    types: HashMap<String, u32>,
}

fn collect_top_level_imports(bytes: &[u8]) -> Result<Vec<(String, ComponentExternalKind)>, String> {
    let mut parser = Parser::new(0);
    let mut depth = 0usize;
    let mut imports = Vec::new();
    let mut offset = 0usize;
    while offset < bytes.len() {
        let payload = parser
            .parse(&bytes[offset..], true)
            .map_err(|e| format!("parse error: {e}"))?;
        match payload {
            wasmparser::Chunk::NeedMoreData(_) => break,
            wasmparser::Chunk::Parsed { consumed, payload } => {
                offset += consumed;
                match payload {
                    Payload::ModuleSection {
                        unchecked_range, ..
                    }
                    | Payload::ComponentSection {
                        unchecked_range, ..
                    } => {
                        offset = unchecked_range.end;
                    }
                    Payload::Version { .. } => depth += 1,
                    Payload::End(_) => depth = depth.saturating_sub(1),
                    Payload::ComponentImportSection(reader) if depth == 1 => {
                        for imp in reader {
                            let imp = imp.map_err(|e| format!("import error: {e}"))?;
                            let kind = match imp.ty {
                                ParserTypeRef::Module(_) => ComponentExternalKind::Module,
                                ParserTypeRef::Func(_) => ComponentExternalKind::Func,
                                ParserTypeRef::Value(_) => ComponentExternalKind::Value,
                                ParserTypeRef::Type(_) => ComponentExternalKind::Type,
                                ParserTypeRef::Instance(_) => ComponentExternalKind::Instance,
                                ParserTypeRef::Component(_) => ComponentExternalKind::Component,
                            };
                            imports.push((imp.name.name.to_owned(), kind));
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    Ok(imports)
}

fn collect_top_level_exports(bytes: &[u8]) -> Result<Vec<(String, ComponentExternalKind)>, String> {
    let mut parser = Parser::new(0);
    let mut depth = 0usize;
    let mut exports = Vec::new();
    let mut offset = 0usize;
    while offset < bytes.len() {
        let payload = parser
            .parse(&bytes[offset..], true)
            .map_err(|e| format!("parse error: {e}"))?;
        match payload {
            wasmparser::Chunk::NeedMoreData(_) => break,
            wasmparser::Chunk::Parsed { consumed, payload } => {
                offset += consumed;
                match payload {
                    Payload::ModuleSection {
                        unchecked_range, ..
                    }
                    | Payload::ComponentSection {
                        unchecked_range, ..
                    } => {
                        offset = unchecked_range.end;
                    }
                    Payload::Version { .. } => depth += 1,
                    Payload::End(_) => depth = depth.saturating_sub(1),
                    Payload::ComponentExportSection(reader) if depth == 1 => {
                        for exp in reader {
                            let exp = exp.map_err(|e| format!("export error: {e}"))?;
                            exports.push((exp.name.name.to_owned(), exp.kind));
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    Ok(exports)
}

fn extract_outer_shell(bytes: &[u8]) -> Result<OuterShell, String> {
    let mut parser = Parser::new(0);
    let mut depth = 0usize;
    let mut offset = 0usize;
    let mut prefix_sections = Vec::new();
    let mut instances = HashMap::new();
    let mut types = HashMap::new();
    let mut next_type = 0u32;
    let mut next_instance = 0u32;

    while offset < bytes.len() {
        let payload = parser
            .parse(&bytes[offset..], true)
            .map_err(|e| format!("outer shell parse error: {e}"))?;
        match payload {
            wasmparser::Chunk::NeedMoreData(_) => break,
            wasmparser::Chunk::Parsed { consumed, payload } => {
                offset += consumed;
                match payload {
                    Payload::Version { .. } => depth += 1,
                    Payload::End(_) => depth = depth.saturating_sub(1),
                    Payload::ComponentTypeSection(reader) if depth == 1 => {
                        let range = reader.range();
                        let mut count = 0u32;
                        for item in reader {
                            item.map_err(|e| format!("outer type error: {e}"))?;
                            count += 1;
                        }
                        next_type += count;
                        prefix_sections.push((
                            ComponentSectionId::Type as u8,
                            bytes[range.start..range.end].to_vec(),
                        ));
                    }
                    Payload::ComponentAliasSection(reader) if depth == 1 => {
                        let range = reader.range();
                        for alias in reader {
                            let alias = alias.map_err(|e| format!("outer alias error: {e}"))?;
                            match alias {
                                ComponentAlias::InstanceExport {
                                    kind: ComponentExternalKind::Type,
                                    ..
                                } => next_type += 1,
                                ComponentAlias::InstanceExport {
                                    kind: ComponentExternalKind::Instance,
                                    ..
                                } => next_instance += 1,
                                ComponentAlias::Outer {
                                    kind: wasmparser::ComponentOuterAliasKind::Type,
                                    ..
                                } => next_type += 1,
                                _ => {}
                            }
                        }
                        prefix_sections.push((
                            ComponentSectionId::Alias as u8,
                            bytes[range.start..range.end].to_vec(),
                        ));
                    }
                    Payload::ComponentImportSection(reader) if depth == 1 => {
                        let range = reader.range();
                        for imp in reader {
                            let imp = imp.map_err(|e| format!("outer import error: {e}"))?;
                            let name = imp.name.name.to_owned();
                            match imp.ty {
                                ParserTypeRef::Instance(_) => {
                                    instances.insert(name, next_instance);
                                    next_instance += 1;
                                }
                                ParserTypeRef::Type(_) => {
                                    types.insert(name, next_type);
                                    next_type += 1;
                                }
                                _ => {}
                            }
                        }
                        prefix_sections.push((
                            ComponentSectionId::Import as u8,
                            bytes[range.start..range.end].to_vec(),
                        ));
                    }
                    Payload::CoreTypeSection(_)
                    | Payload::ModuleSection { .. }
                    | Payload::ComponentSection { .. }
                    | Payload::ComponentInstanceSection(_)
                    | Payload::ComponentCanonicalSection(_)
                    | Payload::ComponentExportSection(_)
                        if depth == 1 =>
                    {
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    let _ = next_type;
    Ok(OuterShell {
        prefix_sections,
        instances,
        types,
    })
}

struct AuxArtifact<'a> {
    bytes: &'a [u8],
    imports: Vec<(String, ComponentExternalKind)>,
    matched: Vec<String>,
}

fn compose(
    outer_bytes: &[u8],
    aux_blobs: &[&[u8]],
    guest_bytes: &[u8],
) -> Result<Vec<u8>, String> {
    if aux_blobs.is_empty() {
        return Err("at least one auxiliary component is required".into());
    }
    let outer = extract_outer_shell(outer_bytes)?;
    let guest_imports = collect_top_level_imports(guest_bytes)?;
    let guest_exports = collect_top_level_exports(guest_bytes)?;

    let mut aux_list = Vec::with_capacity(aux_blobs.len());
    for (idx, &aux_bytes) in aux_blobs.iter().enumerate() {
        let aux_imports = collect_top_level_imports(aux_bytes)?;
        let aux_exports = collect_top_level_exports(aux_bytes)?;
        let matched: Vec<String> = aux_exports
            .iter()
            .filter(|(name, kind)| {
                *kind == ComponentExternalKind::Instance
                    && guest_imports
                        .iter()
                        .any(|(imp, imp_kind)| imp == name && *imp_kind == ComponentExternalKind::Instance)
            })
            .map(|(name, _)| name.clone())
            .collect();
        if matched.is_empty() {
            return Err(format!(
                "auxiliary #{idx} exports no instance imported by guest"
            ));
        }
        aux_list.push(AuxArtifact {
            bytes: aux_bytes,
            imports: aux_imports,
            matched,
        });
    }

    let mut out = Component::new();
    for (id, data) in &outer.prefix_sections {
        out.section(&RawSection { id: *id, data });
    }

    let mut next_instance = outer.instances.len() as u32;
    let mut next_func = 0u32;

    for aux in &aux_list {
        out.section(&RawSection {
            id: ComponentSectionId::Component as u8,
            data: aux.bytes,
        });
    }
    let guest_comp_idx = aux_list.len() as u32;

    out.section(&RawSection {
        id: ComponentSectionId::Component as u8,
        data: guest_bytes,
    });

    let mut aux_iface_indices: HashMap<String, u32> = HashMap::new();
    for (aux_comp_idx, aux) in aux_list.iter().enumerate() {
        let mut aux_args = Vec::with_capacity(aux.imports.len());
        for (name, kind) in &aux.imports {
            let (arg_kind, idx) = match kind {
                ComponentExternalKind::Instance => {
                    let idx = aux_iface_indices
                        .get(name.as_str())
                        .copied()
                        .or_else(|| outer.instances.get(name).copied())
                        .ok_or_else(|| {
                            format!("missing outer instance import {name:?} for auxiliary")
                        })?;
                    (ComponentExportKind::Instance, idx)
                }
                ComponentExternalKind::Type => {
                    let idx = outer
                        .types
                        .get(name)
                        .copied()
                        .ok_or_else(|| format!("missing outer type import {name:?} for auxiliary"))?;
                    (ComponentExportKind::Type, idx)
                }
                other => {
                    return Err(format!(
                        "unsupported auxiliary import kind {other:?} for {name}"
                    ));
                }
            };
            aux_args.push((name.as_str(), arg_kind, idx));
        }

        let mut inst_sec = ComponentInstanceSection::new();
        inst_sec.instantiate(aux_comp_idx as u32, aux_args);
        out.section(&inst_sec);
        let inst_aux = next_instance;
        next_instance += 1;

        let mut alias_aux = ComponentAliasSection::new();
        for iface in &aux.matched {
            alias_aux.alias(Alias::InstanceExport {
                kind: ComponentExportKind::Instance,
                instance: inst_aux,
                name: iface.as_str(),
            });
            aux_iface_indices.insert(iface.clone(), next_instance);
            next_instance += 1;
        }
        out.section(&alias_aux);
    }

    let mut guest_args = Vec::with_capacity(guest_imports.len());
    for (name, kind) in &guest_imports {
        let (arg_kind, idx) = if let Some(&aux_idx) = aux_iface_indices.get(name.as_str()) {
            (ComponentExportKind::Instance, aux_idx)
        } else {
            match kind {
                ComponentExternalKind::Instance => {
                    let idx = outer.instances.get(name).copied().ok_or_else(|| {
                        format!("missing outer instance import {name:?} for guest")
                    })?;
                    (ComponentExportKind::Instance, idx)
                }
                ComponentExternalKind::Type => {
                    let idx = outer.types.get(name).copied().ok_or_else(|| {
                        format!("missing outer type import {name:?} for guest")
                    })?;
                    (ComponentExportKind::Type, idx)
                }
                other => return Err(format!("unsupported guest import kind {other:?} for {name}")),
            }
        };
        guest_args.push((name.as_str(), arg_kind, idx));
    }

    let mut inst_sec_guest = ComponentInstanceSection::new();
    inst_sec_guest.instantiate(guest_comp_idx, guest_args);
    out.section(&inst_sec_guest);
    let inst_guest = next_instance;
    next_instance += 1;

    let mut alias_exports = ComponentAliasSection::new();
    let mut exported = Vec::with_capacity(guest_exports.len());
    for (name, kind) in &guest_exports {
        let enc_kind = match kind {
            ComponentExternalKind::Func => {
                let idx = next_func;
                next_func += 1;
                exported.push((name.as_str(), ComponentExportKind::Func, idx));
                ComponentExportKind::Func
            }
            ComponentExternalKind::Instance => {
                let idx = next_instance;
                next_instance += 1;
                exported.push((name.as_str(), ComponentExportKind::Instance, idx));
                ComponentExportKind::Instance
            }
            _ => continue,
        };
        alias_exports.alias(Alias::InstanceExport {
            kind: enc_kind,
            instance: inst_guest,
            name: name.as_str(),
        });
    }
    out.section(&alias_exports);

    let mut exports = ComponentExportSection::new();
    for (name, kind, idx) in exported {
        exports.export(name, kind, idx, None);
    }
    out.section(&exports);

    Ok(out.finish())
}

fn main() {
    let mut args = env::args().skip(1);
    let mut catalog_path: Option<String> = None;
    let mut positional = Vec::new();
    while let Some(arg) = args.next() {
        if arg == "--catalog" {
            let Some(path) = args.next() else {
                eprintln!("--catalog requires a path");
                process::exit(2);
            };
            catalog_path = Some(path);
        } else {
            positional.push(arg);
        }
    }
    if positional.len() < 4 {
        eprintln!(
            "Usage: browser-compose [--catalog <catalog.json>] <outer-shell.wasm> <aux1.wasm> [<aux2.wasm> ...] <raw-agent.component.wasm> <output.component.wasm>"
        );
        process::exit(2);
    }
    let outer = fs::read(&positional[0]).unwrap_or_else(|e| panic!("read {}: {e}", positional[0]));
    let guest_path = &positional[positional.len() - 2];
    let output_path = &positional[positional.len() - 1];
    let aux_owned: Vec<Vec<u8>> = positional[1..positional.len() - 2]
        .iter()
        .map(|p| fs::read(p).unwrap_or_else(|e| panic!("read {p}: {e}")))
        .collect();
    let aux_refs: Vec<&[u8]> = aux_owned.iter().map(Vec::as_slice).collect();
    let guest = fs::read(guest_path).unwrap_or_else(|e| panic!("read {guest_path}: {e}"));
    let mut composed = compose(&outer, &aux_refs, &guest).unwrap_or_else(|e| {
        eprintln!("compose failed: {e}");
        process::exit(1);
    });
    if let Some(catalog_path) = catalog_path {
        let catalog_bytes = fs::read(&catalog_path)
            .unwrap_or_else(|e| panic!("read catalog {catalog_path}: {e}"));
        if catalog_bytes.len() > 1024 * 1024 {
            eprintln!("agent catalog exceeds 1 MiB: {catalog_path}");
            process::exit(1);
        }
        if std::str::from_utf8(&catalog_bytes).is_err() {
            eprintln!("agent catalog must be valid UTF-8: {catalog_path}");
            process::exit(1);
        }
        CustomSection {
            name: "microcrab:agent-catalog@1".into(),
            data: Cow::Borrowed(&catalog_bytes),
        }
        .append_to_component(&mut composed);
    }
    fs::write(output_path, composed).unwrap_or_else(|e| panic!("write {output_path}: {e}"));
}
