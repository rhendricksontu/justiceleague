-- One-off cleanup: remove the 4 photo attachments and 1 file attachment currently
-- in chat history, per request. Reactions cascade on delete; null out any replies
-- that point at these rows first so the delete can't trip a foreign-key check.
update public.messages set reply_to = null
where reply_to in (
  '89706456-4743-4BCD-856C-4BA92C893627',
  '21358C1B-3EB9-4353-B00C-FEB8CF768751',
  '294C94D6-F5C9-415E-A336-9AED9D31EF0E',
  '127AF0C5-8724-4AA0-988B-C524591BAA33',
  '06EDBDB0-F4DF-41F9-96AA-87BF5E9D50EC'
);

delete from public.messages
where id in (
  '89706456-4743-4BCD-856C-4BA92C893627',
  '21358C1B-3EB9-4353-B00C-FEB8CF768751',
  '294C94D6-F5C9-415E-A336-9AED9D31EF0E',
  '127AF0C5-8724-4AA0-988B-C524591BAA33',
  '06EDBDB0-F4DF-41F9-96AA-87BF5E9D50EC'
);
