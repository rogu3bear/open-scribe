require_relative 'check_offline_boundary'

def rejected
  yield
  abort 'unexpected network access accepted'
rescue OfflineBoundary::Rejected
  true
end

owner = OfflineBoundary::OWNER
source = File.binread(File.join(__dir__, '../apps/macos/Sources', owner))
OfflineBoundary.audit_source(owner, source)
rejected { OfflineBoundary.audit_source(owner, "URLSession.shared\n" + source) }
rejected { OfflineBoundary.audit_source(owner, source + "\n") }
rejected { OfflineBoundary.audit_source(owner, source.sub('permitCatalogDownload()', 'unsafe()')) }
rejected { OfflineBoundary.audit_source('App.swift', 'await speech.download(model)') }
rejected { OfflineBoundary.audit_source(OfflineBoundary::SHEET, OfflineBoundary::ACTION * 2) }
rejected { OfflineBoundary.audit_rust('crates/open-scribe-memory/src/authorization.rs', 'std::net::TcpStream') }
imports = OfflineBoundary::IMPORTS.map { |name| ['app', name] }
objects = imports.map { |_, name| ['SpeechTranscriptionModel.o', name] }
OfflineBoundary.audit_symbols(imports, objects)
rejected { OfflineBoundary.audit_symbols(imports, imports) }
rejected { OfflineBoundary.audit_symbols(imports + [['app', '_nw_connection_create']], objects) }
puts 'OFFLINE_BOUNDARY_CONTRACT_GREEN'
