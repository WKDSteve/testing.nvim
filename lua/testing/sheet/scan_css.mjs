// The last target of a scan (testing sheets scan): CSS paths to one element, for an element that neither role and name,
// test id nor text find alone. Both engines run this function inside the page (Playwright takes the function, the webview
// runner its source), so it uses nothing outside its own body. The paths from the element upwards that find only it in its
// tree, the shortest first: an id that does not look generated, else the tag with its place among the siblings of that tag. Inside a shadow
// root the path of the host goes in front (a descendant: Playwright's CSS reaches into open shadow roots). A path names
// a place in the page, not a meaning: a changed layout breaks it, so the element says `fragile`. The caller checks each
// against the element, as every target, and takes the first that holds: Playwright's CSS also looks into shadow roots,
// where a short path of the page may find a second one.
export function cssPaths(element) {
  // `:r1:` and the like, long runs of digits or hex: ids a framework makes anew at every load
  const generated = (id) => /:|\d{3,}|[0-9a-f]{8,}/i.test(id);
  const pathsOf = (el) => {
    const root = el.getRootNode();
    const alone = (selector) => {
      const found = root.querySelectorAll(selector);
      return found.length === 1 && found[0] === el;
    };
    const parts = [];
    const paths = [];
    for (let node = el; node && node.nodeType === 1; node = node.parentElement) {
      if (node.id && !generated(node.id)) {
        const own = '#' + CSS.escape(node.id);
        if (root.querySelectorAll(own).length === 1) {
          parts.unshift(own);
          paths.push(parts.join(' > '));
          break;
        }
      }
      let part = CSS.escape(node.localName);
      const siblings = node.parentNode ? [...node.parentNode.children].filter((c) => c.localName === node.localName) : [];
      if (siblings.length > 1) part += ':nth-of-type(' + (siblings.indexOf(node) + 1) + ')';
      parts.unshift(part);
      if (alone(parts.join(' > '))) paths.push(parts.join(' > '));
    }
    if (!root.host) return paths;
    const host = pathsOf(root.host)[0];
    return host ? paths.map((path) => host + ' ' + path) : [];
  };
  return pathsOf(element);
}
