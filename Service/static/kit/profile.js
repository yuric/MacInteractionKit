(() => {
  'use strict';

  for (const app of document.querySelectorAll('[data-profile-app]')) {
    const status = app.querySelector('[data-profile-copy-status]');
    app.querySelector('[data-profile-copy-actions]').hidden = false;

    for (const button of app.querySelectorAll('[data-profile-copy]')) {
      const source = document.getElementById(button.dataset.profileCopy);

      button.addEventListener('click', async () => {
        try {
          await navigator.clipboard.writeText(source.textContent);
          status.textContent = button.dataset.copySuccess;
        } catch {
          const details = source.closest('details');
          details.hidden = false;
          details.open = true;
          source.scrollIntoView({block: 'nearest'});

          const selection = window.getSelection();
          selection?.selectAllChildren(source);
          status.textContent = selection && !selection.isCollapsed
            ? 'Text selected. Use your browser’s Copy command.'
            : 'Select and copy the text shown above.';
        }
      });
    }
  }
})();
