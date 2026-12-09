const MODAL_DIALOG_SELECTOR =
  'dialog[open], [role="dialog"][aria-modal="true"], [role="alertdialog"][aria-modal="true"]';
const OVERLAY_MENU_SELECTOR = '[data-ds-overlay-menu="true"]';

let modalDialogOrderSeq = 0;
const modalDialogOrder = new WeakMap();

export const registerModalDialog = element => {
  if (!element) return;
  modalDialogOrderSeq += 1;
  modalDialogOrder.set(element, modalDialogOrderSeq);
};

export const unregisterModalDialog = element => {
  if (!element) return;
  modalDialogOrder.delete(element);
};

export const isOverlayElementVisible = element => {
  if (!element || !element.isConnected) return false;
  let current = element;
  while (current && current instanceof HTMLElement) {
    if (
      current.hidden ||
      current.getAttribute('aria-hidden') === 'true' ||
      current.style.display === 'none' ||
      current.style.visibility === 'hidden'
    ) {
      return false;
    }
    const computed = window.getComputedStyle?.(current);
    if (
      computed &&
      (computed.display === 'none' || computed.visibility === 'hidden')
    ) {
      return false;
    }
    current = current.parentElement;
  }
  return true;
};

const isCandidateAboveTop = (top, candidate) => {
  if (top.contains(candidate)) return true;
  if (candidate.contains(top)) return false;

  const topIsNative = top.tagName === 'DIALOG';
  const candidateIsNative = candidate.tagName === 'DIALOG';
  if (candidateIsNative !== topIsNative) {
    return candidateIsNative;
  }

  const topOrder = modalDialogOrder.get(top);
  const candidateOrder = modalDialogOrder.get(candidate);
  if (topOrder !== undefined && candidateOrder !== undefined) {
    return candidateOrder > topOrder;
  }

  // Fallback to DOM order when either dialog is unregistered.
  return true;
};

export const getTopmostModalDialog = () => {
  const visibleDialogs = Array.from(
    document.querySelectorAll(MODAL_DIALOG_SELECTOR)
  ).filter(isOverlayElementVisible);

  if (!visibleDialogs.length) return null;

  return visibleDialogs.reduce((top, candidate) =>
    isCandidateAboveTop(top, candidate) ? candidate : top
  );
};

export const hasBlockingModalDialog = (container = null) => {
  const topmostDialog = getTopmostModalDialog();
  if (!topmostDialog) return false;
  if (!container) return true;
  return !topmostDialog.contains(container);
};

export const hasOpenNestedOverlay = container => {
  if (!container || typeof container.querySelectorAll !== 'function') {
    return false;
  }
  return Array.from(container.querySelectorAll(OVERLAY_MENU_SELECTOR)).some(
    overlay => overlay !== container && isOverlayElementVisible(overlay)
  );
};

export const isFocusLost = element =>
  !element ||
  element === document.body ||
  element === document.documentElement ||
  !element.isConnected;

export const hasBlockingTopLayer = (container = null) =>
  hasBlockingModalDialog(container) ||
  Array.from(document.querySelectorAll(OVERLAY_MENU_SELECTOR)).some(overlay =>
    isOverlayElementVisible(overlay)
  );
