// Exercise the compatibility branches without installing a different Safari.
Object.defineProperty(window, 'navigation', {value: undefined});
Object.defineProperty(Element.prototype, 'checkVisibility', {value: undefined});
