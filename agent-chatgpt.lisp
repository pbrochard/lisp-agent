;;;; agent.lisp — a recursive agent loop in Common Lisp
;;;;
;;;; The agent's only tool is EVAL. Homoiconicity does the rest:
;;;; the model writes Lisp, the loop runs it, the result flows back.
;;;;
;;;; Usage:
;;;;   export KEYPROXY_URL=http://keyproxy:8080   ; see keyproxy/, run.sh
;;;;   sbcl --load load.lisp --eval '(chatgpt:run "What is the 30th Fibonacci number? Compute it.")'
;;;;
;;;; Memory: the full conversation persists to memory.json between runs.
;;;;   (chatgpt:run "My name is Jamie.")
;;;;   ...later, in a fresh process...
;;;;   (chatgpt:run "What is my name?")   ; => it remembers
;;;;   (chatgpt:forget)                   ; wipe the slate

(defpackage :agent-chatgpt
  (:use :cl :utils :http-utils :openai-utils :common)
  (:export #:run #:use #:forget #:model #:*models* #:llm #:usage)
  (:nicknames :gpt :chatgpt :oai))

(in-package :agent-chatgpt)

(defparameter *endpoint* (proxy-url "openai/v1/responses"))
(defparameter *model* "gpt-6.2-sol")

(defparameter *models* nil)

(defparameter *turn-usage* nil
  "The token usage of the last turn, summed over all its model calls with
ADD-USAGE, kept so USAGE can show what the turn cost. NIL until a turn has
run.")

(defconstant MEMORY-FILE "/agent/data/memory-chatgpt.json")

;;; --- the tool: a Lisp REPL ---------------------------------------------

(defparameter *tools*
  (vector
   (obj "type" "function"
        "name" (lisp-eval-tool-name)
        "description" (lisp-eval-tool-description)
        "parameters" (lisp-eval-tool-parameters)
        "strict" nil)))

(defun item-type-p (type item)
  (equal (gethash "type" item) type))

(defun execute-function-call (call)
  "Turn one function_call item from the model into its function_call_output."
  (let* ((args (shasht:read-json (gethash "arguments" call)))
         (result (run-lisp-eval-tool (gethash "name" call) args)))
    (print-tool-trace (gethash "form" args) result)
    (obj "type" "function_call_output"
         "call_id" (gethash "call_id" call)
         "output" result)))

;;; --- talking to the model ----------------------------------------------
;;; The Responses API, not Chat Completions: the latter refuses function tools
;;; on a reasoning model. With "store" false OpenAI keeps nothing, so the
;;; model's reasoning comes back encrypted, to be resent with the history.

(defun call-model (items)
  (http-post-json
   *endpoint*
   '(("content-type" . "application/json"))
   (obj "model" *model*
        "instructions" system-prompt
        "input" (coerce items 'vector)
        "tools" *tools*
        "store" nil
        "include" (vector "reasoning.encrypted_content"))
   :read-timeout 120000))

;;; --- the loop itself ----------------------------------------------------
;;; An agent is a recursive function over a growing list of items.
;;; Base case: the model answers in words. Recursive case: it asks
;;; for tools, we run them, and recur with the enriched history.

(defun agent-loop (items)
  "Returns the complete item history, final answer included."
  (let* ((response (call-model items))
         (output (coerce (gethash "output" response) 'list))
         (calls (remove-if-not (lambda (item) (item-type-p "function_call" item)) output)))
    (setf *turn-usage* (add-usage *turn-usage* (gethash "usage" response)))
    (if calls
        (agent-loop (append items output (mapcar #'execute-function-call calls)))
        (append items output))))

(defun answer-item-p (item)
  (or (item-type-p "reasoning" item)
      (equal (gethash "role" item) "assistant")))

(defun final-text (history)
  "The answer closing HISTORY: the text, or refusal, of the assistant messages
after the last prompt or tool output."
  (with-output-to-string (out)
    (loop for item in (nreverse (loop for item in (reverse history)
                                      while (answer-item-p item) collect item))
          when (item-type-p "message" item)
            do (loop for part across (gethash "content" item)
                     do (write-string (or (gethash "text" part) (gethash "refusal" part) "") out)))))

;;; --- entry point ------------------------------------------------------------

(defun use () nil)


(defun run (prompt)
  (use)
  (set-status status-thinking)
  (setf *turn-usage* nil)
  (let ((history
         (with-timing ((recorded-agent-name))
          (remember
           (agent-loop
            (append (recall) (list (obj "role" "user" "content" prompt))))))))
    (print-answer (final-text history))
    (print-run-footer *model* (openai-utils:format-usage-tokens *turn-usage*))
    (set-status status-ok)))

(defun use ()
  (setf *current-run-fn* #'run
		*current-model* *model*
		*memory-file* (pathname MEMORY-FILE)
		*system-message* '())
  (remember-agent "AGENT-CHATGPT")
  (set-status STATUS-OK)
  *model*)

(defun forget ()
  (forget-mem MEMORY-FILE))

(defun list-models ()
  (unless *models*
    (setf *models*
            (gethash "data"
                     (http-get-json (proxy-url "openai/v1/models")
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
  "Report this account's usage. The last turn's token counts, summed over
its model calls, come first, when there was one -- what that turn cost --
then GET-USAGE's account report: the provider's own balance, daily tokens or
identity. DATE, a \"YYYY-MM-DD\" string, picks the day and defaults to
today."
  (openai-utils:print-usage-tokens *turn-usage*)
  (openai-utils:get-usage :openai :date date))
