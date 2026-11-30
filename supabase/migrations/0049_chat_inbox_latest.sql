-- =============================================================================
-- VSM Growth Operations — 0049 Chat inbox, newest first
-- One call for the floating chat button and the chat list: every conversation you're in, ordered by its latest
-- message, with the last message preview, who sent it, and your unread count. Direct chats are named after
-- the other person.
-- =============================================================================
create or replace function my_chat_inbox(p_limit int default 50)
returns table(channel_id uuid, name text, channel_type text, description text, last_message_at timestamptz,
              last_body text, last_author text, last_mine boolean, unread int)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.id,
         case when c.channel_type = 'DIRECT'
              then coalesce((select e.full_name from chat_channel_members o join employees e on e.id = o.employee_id
                              where o.channel_id = c.id and o.employee_id <> m.employee_id limit 1), 'Direct message')
              else c.name end,
         c.channel_type, c.description,
         lm.created_at, left(regexp_replace(lm.body, '\s+', ' ', 'g'), 140), la.full_name, lm.author_id = m.employee_id,
         (select count(*)::int from chat_messages x where x.channel_id = c.id and x.deleted_at is null
            and x.author_id <> m.employee_id and x.created_at > coalesce(m.last_read_at, m.joined_at))
    from chat_channel_members m
    join chat_channels c on c.id = m.channel_id and c.archived_at is null
    left join lateral (select x.created_at, x.body, x.author_id from chat_messages x
                        where x.channel_id = c.id and x.deleted_at is null
                        order by x.created_at desc limit 1) lm on true
    left join employees la on la.id = lm.author_id
   where m.employee_id = current_employee_id() and c.org_id = current_org_id()
   order by coalesce(lm.created_at, c.created_at) desc
   limit least(greatest(coalesce(p_limit, 50), 1), 200)
$$;
revoke all on function my_chat_inbox(int) from public, anon;
grant execute on function my_chat_inbox(int) to authenticated;
