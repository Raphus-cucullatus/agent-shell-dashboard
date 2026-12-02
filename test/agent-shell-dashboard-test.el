;;; agent-shell-dashboard-test.el --- Transcript regression tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-shell-dashboard)

(ert-deftest agent-shell-dashboard-test-modus-after-compilation ()
  (let* ((colors '(blue-warmer fg-dim red-warmer cyan-cooler yellow-warmer
                  magenta-cooler green-cooler bg-green-subtle bg-yellow-subtle
                  bg-red-subtle green-faint border red bg-cyan-subtle))
         (compiled (cl-letf (((symbol-function 'modus-themes-with-colors) nil))
                     (let ((function (symbol-function 'agent-shell-dashboard--apply-theme-faces))
                           (byte-compile-warnings nil))
                       (if (subrp function) function (byte-compile function)))))
         (active t) applied)
    (cl-letf (((symbol-function 'agent-shell-dashboard--modus-active-p) (lambda () active))
              ((symbol-function 'modus-themes-with-colors)
               (cons 'macro
                     (lambda (&rest body)
                       `(let ,(mapcar (lambda (color) (list color "#112233")) colors)
                          ,@body))))
              ((symbol-function 'face-spec-set)
               (lambda (face spec &rest _args) (push (cons face spec) applied))))
      ;; The macro becomes available only after the caller has been compiled.
      (funcall compiled)
      (let ((spec (cdr (assq 'agent-shell-dashboard-banner applied))))
        (should (equal (plist-get (cdr (car spec)) :foreground) "#112233")))
      (setq active nil applied nil)
      (funcall compiled)
      (should (= (length applied) (length agent-shell-dashboard--faces)))
      (should (seq-every-p (lambda (entry) (null (cdr entry))) applied)))))

;;; agent-shell-dashboard-test.el ends here
