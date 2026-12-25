;;;; agent-thaura.lisp — a recursive agent loop in Common Lisp
;;;;
;;;; The agent's only tool is EVAL. Homoiconicity does the rest:
;;;; the model writes Lisp, the loop runs it, the result flows back.
;;;;
;;;; Usage:
;;;;   export KEYPROXY_URL=http://keyproxy:8080   ; see keyproxy/, run.sh
;;;;   sbcl --load agent-thaura.lisp --eval '(thaura:run "What is the 30th Fibonacci number? Compute it.")'
;;;;
;;;; Memory: the full conversation persists to memory-thaura.json between runs.
;;;;   (thaura:run "My name is Jamie.")
;;;;   ...later, in a fresh process...
;;;;   (thaura:run "What is my name?")   ; => it remembers
;;;;   (thaura:forget)                   ; wipe the slate

(defpackage :agent-thaura
  (:use :cl :utils :http-utils :openai-utils :common)
  (:export #:run #:use #:forget #:model #:*models* #:llm #:usage)
  (:nicknames :th :thaura))

(in-package :agent-thaura)

(defparameter *endpoint* (proxy-url "thaura/v1/chat/completions"))
(defparameter *model* "thaura")

(defparameter *models* nil)

(defparameter *last-usage* nil
  "The token usage the last model call reported, kept so USAGE can show
what a turn cost. NIL until a call is made.")

(defconstant MEMORY-FILE "/agent/data/memory-thaura.json")

;;; --- the tool: a Lisp REPL ---------------------------------------------

(defparameter *tools*
  (vector
   (obj "type" "function"
        "function"
        (obj "name" (lisp-eval-tool-name)
             "description" (lisp-eval-tool-description)
             "parameters" (lisp-eval-tool-parameters)))))

;;; --- talking to the model ----------------------------------------------

(defun call-model (messages)
  (http-post-json
   *endpoint*
   '(("content-type" . "application/json"))
   (obj "model" *model*
        "messages" (coerce (cons (obj "role" "system" "content" system-prompt)
                                 messages)
                           'vector)
        "tools" *tools*)
   ;; Thaura always thinks before it answers, so a reply can take minutes:
   ;; wait as long as keyproxy's own proxy_read_timeout.
   :read-timeout 300000))

;;; --- the loop itself ----------------------------------------------------
;;; An agent is a recursive function over a growing list of messages.
;;; Base case: the model answers in words. Recursive case: it asks
;;; for tools, we run them, and recur with the enriched history.

(defun agent-loop (messages)
  "Returns the complete message history, final answer included."
  (let* ((response (call-model messages))
         (message (ref response "choices" 0 "message"))
         (tool-calls (gethash "tool_calls" message)))
    (setf *last-usage* (gethash "usage" response))
    (if (and tool-calls (not (eq tool-calls :null)) (plusp (length tool-calls)))
        (agent-loop (append messages
                            (list message)
                            (map 'list #'execute tool-calls)))
        (append messages (list message)))))

;;; --- entry point ------------------------------------------------------------

(defun use () nil)


(defun run (prompt)
  (use)
  (set-status status-thinking)
  (let ((history
         (with-timing ((recorded-agent-name))
          (remember
           (agent-loop
            (append (recall) (list (obj "role" "user" "content" prompt))))))))
    (print-answer (message-text (car (last history))))
    (print-run-footer *model* (openai-utils:format-usage-tokens *last-usage*))
    (set-status status-ok)))

(defun use ()
  (setf *current-run-fn* #'run
		*current-model* *model*
		*memory-file* (pathname MEMORY-FILE)
		*system-message* '())
  (remember-agent "AGENT-THAURA")
  (set-status STATUS-OK)
  *model*)

(defun forget ()
  (forget-mem MEMORY-FILE))

(defun list-models ()
  (unless *models*
    (setf *models*
            (gethash "data"
                     (http-get-json (proxy-url "thaura/v1/models")
                                    :headers '(("content-type" . "application/json")))))))

(defun model (&optional num)
  "List this agent's models, numbered, marking the one in use, or --
with NUM -- switch to model number NUM. One entry point, like EFFORT."
  (list-models)
  (when num
    (setf *model* (model-id *models* num))
    (use))
  (print-model-ids *models* :current *model*)
  *model*)

(defun llm ()
  (list-models)
  (loop for p across *models*
		for index from 1
		do
		   (maphash (lambda (k v)
					  (format t "~&~a~a: ~a~%"
							  (if (string-equal k "id") (format nil "[~a] " index) "")
							  k v))
					p)
		   (format t "~&__________~%")))

(defun usage (&optional date)
  "Report this account's usage: the last model call's token counts, when
there was one. Thaura exposes no balance or usage endpoint for an API key,
only its Settings -> API keys page. DATE is accepted so (usage) is uniform
across agents and ignored."
  (declare (ignore date))
  (openai-utils:print-usage-tokens *last-usage*)
  (format t "~&(Thaura exposes no balance or usage over the API: see Settings -> API keys on thaura.ai.)~%"))
