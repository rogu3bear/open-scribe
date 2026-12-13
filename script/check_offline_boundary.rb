# ADR 0008 permits one explicit catalog download. Keep the binary and
# source checks independent of runtime IP denial. A new API, caller or
# change to the reviewed transfer must be examined before updating pins.
require 'digest'
require 'open3'

module OfflineBoundary
  OWNER = 'OpenScribeApp/Stores/SpeechTranscriptionModel.swift'.freeze
  SHEET = 'OpenScribeApp/Views/SpeechModelSheet.swift'.freeze
  ACTION = 'Button("Download") { Task { await speech.download(model) } }'.freeze
  IMPORTS = %w[_OBJC_CLASS_$_NSURLSession _OBJC_CLASS_$_NSURLSessionConfiguration].freeze
  NETWORK = /URLSession|NSURLConnection|_nw_|CFSocket|CFStream|CFNetwork/
  SOURCE = /URLSession|NWConnection|NWPathMonitor|import\s+Network|CFSocket|URLRequest|WKWebView|NSURLConnection|CFStream|CFNetwork|CatalogOriginTransfer|\.\s*download\b/
  class Rejected < StandardError; end
  module_function

  def audit_rust(path, bytes)
    if path == 'crates/open-scribe-memory/src/authorization.rs'
      bytes = bytes.sub(/^    if lower\.parse::<std::net::Ipv4Addr>\(\)\.is_ok\(\) \{$/, '')
    end
    raise Rejected, "unexpected network API in #{path}" if bytes.match?(/std::net|TcpStream|TcpListener|UdpSocket|ToSocketAddrs/)
  end

  def audit_source(path, bytes)
    if path == OWNER
      transfer = bytes[/^private final class CatalogOriginTransfer:.*\z/m]
      method = bytes[/^  func download\(.*?^  \}/m]
      unless transfer && method &&
             Digest::SHA256.hexdigest(transfer) == '072d38f66b708e2d0ed297928d93d4c9e24c047f36765d0ecba6c9f69229913a' &&
             Digest::SHA256.hexdigest(method) == '26c81d099632cb703b27f98a476a287b69fb358a90ab6b976cce075b1823aa84'
        raise Rejected, 'review catalog transfer or download method changes'
      end
      bytes = bytes.sub(transfer, '').sub(method, '')
    elsif path == SHEET
      raise Rejected, 'missing explicit Download button' unless bytes.include?(ACTION)
      bytes = bytes.sub(ACTION, '')
    end
    raise Rejected, "unexpected networking API in #{path}" if SOURCE.match?(bytes)
  end

  def symbols(*paths)
    out, error, result = Open3.capture3('nm', '-A', '-u', *paths)
    raise Rejected, "symbol inspection failed: #{error}" unless result.success? && !out.empty?
    out.lines.grep(NETWORK).map { |line| line.strip.split(/:\s+/, 2) }
  end

  def audit_symbols(linked, objects)
    raise Rejected, 'unexpected linked network imports' unless linked.map(&:last).sort == IMPORTS.sort
    expected = IMPORTS.map { |name| ['SpeechTranscriptionModel.o', name] }
    actual = objects.map { |path, name| [File.basename(path), name] }
    raise Rejected, 'unexpected network import owner' unless actual.sort == expected.sort
  end

  def run(product, executable)
    base = 'apps/macos/Sources'
    paths = Dir.glob("#{base}/**/*", File::FNM_DOTMATCH).select { |p| File.file?(p) }
    raise Rejected, 'catalog source missing' unless [OWNER, SHEET].all? { |p| paths.include?("#{base}/#{p}") }
    paths.each { |p| audit_source(p.delete_prefix("#{base}/"), File.binread(p)) }
    rust = Dir.glob('crates/**/*.rs', File::FNM_DOTMATCH)
    raise Rejected, 'missing Rust sources' if rust.empty?
    rust.each { |p| audit_rust(p, File.binread(p)) }
    objects = Dir.glob("#{product}/Build/Intermediates.noindex/OpenScribe.build/Debug/OpenScribeApp.build/Objects-normal/arm64/*.o")
    raise Rejected, 'missing candidate objects' if objects.empty?
    audit_symbols(symbols(executable + '.debug.dylib', executable), symbols(*objects))
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    OfflineBoundary.run(*ARGV)
    puts 'OFFLINE_CATALOG_BOUNDARY_GREEN'
  rescue StandardError => e
    abort "OFFLINE_CATALOG_BOUNDARY_RED: #{e.message}"
  end
end
