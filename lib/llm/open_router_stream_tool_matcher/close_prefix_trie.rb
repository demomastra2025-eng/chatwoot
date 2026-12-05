# frozen_string_literal: true

# Compressed prefix trie over closing-bracket signatures (`}` / `]`) for O(K) open-slot candidate lookup.
class Llm::OpenRouterStreamToolMatcher::ClosePrefixTrie
  def initialize
    @root = new_node(''.b)
  end

  def insert(sig, target)
    node = @root
    pos = 0
    sig_len = sig.bytesize
    loop do
      node[:count] += 1
      return (node[:targets][target] = true) if pos == sig_len

      node, pos = descend_or_split!(node, sig, pos, sig_len, target)
      return unless node
    end
  end

  def delete(sig, target)
    path = find_exact_path(sig)
    return unless path && path.last[:targets].delete(target)

    path.each { |node| node[:count] -= 1 }
  end

  def each_matching(prefix, &)
    node = find_prefix_node(prefix)
    return unless node && node[:count].positive?

    each_in_subtree(node, &)
  end

  private

  def new_node(edge) = { edge: edge, children: {}, targets: {}.compare_by_identity, count: 0 }

  def descend_or_split!(node, sig, pos, sig_len, target)
    first_byte = sig.getbyte(pos)
    child = node[:children][first_byte]
    return [nil, sig_len].tap { node[:children][first_byte] = new_leaf(sig.byteslice(pos, sig_len - pos), target) } unless child

    lcp = common_prefix_len(child[:edge], sig, pos)
    child = split_child!(node, first_byte, child, lcp) if lcp < child[:edge].bytesize
    [child, pos + lcp]
  end

  def new_leaf(edge, target)
    leaf = new_node(edge)
    leaf[:targets][target] = true
    leaf[:count] = 1
    leaf
  end

  def split_child!(parent, first_byte, child, lcp)
    edge = child[:edge]
    mid = new_node(edge.byteslice(0, lcp))
    mid[:count] = child[:count]
    child[:edge] = edge.byteslice(lcp, edge.bytesize - lcp)
    mid[:children][child[:edge].getbyte(0)] = child
    parent[:children][first_byte] = mid
  end

  def find_exact_path(sig)
    node = @root
    path = [node]
    pos = 0
    sig_len = sig.bytesize
    while pos < sig_len
      child = node[:children][sig.getbyte(pos)]
      return nil unless child && edge_matches?(child[:edge], sig, pos)

      pos += child[:edge].bytesize
      node = child
      path << node
    end
    path
  end

  def find_prefix_node(prefix)
    node = @root
    pos = 0
    pref_len = prefix.bytesize
    while pos < pref_len
      child = node[:children][prefix.getbyte(pos)]
      return nil unless child && child[:count].positive?

      edge = child[:edge]
      rem = pref_len - pos
      return prefix_matches_edge?(edge, prefix, pos, rem) ? child : nil if rem <= edge.bytesize
      return nil unless edge_matches?(edge, prefix, pos)

      pos += edge.bytesize
      node = child
    end
    node
  end

  def each_in_subtree(node, &)
    node[:targets].each_key(&)
    node[:children].each_value { |child| each_in_subtree(child, &) if child[:count].positive? }
  end

  def common_prefix_len(edge, sig, pos)
    max_len = [edge.bytesize, sig.bytesize - pos].min
    idx = 0
    idx += 1 while idx < max_len && edge.getbyte(idx) == sig.getbyte(pos + idx)
    idx
  end

  def edge_matches?(edge, str, pos)
    elen = edge.bytesize
    elen <= str.bytesize - pos && prefix_matches_edge?(edge, str, pos, elen)
  end

  def prefix_matches_edge?(edge, str, pos, len)
    idx = 0
    while idx < len
      return false unless edge.getbyte(idx) == str.getbyte(pos + idx)

      idx += 1
    end
    true
  end
end
