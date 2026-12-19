-- The first recipe in the book: Ryan's creamy blueberry pie, a tip of the cap
-- to the ladies. Ryan is an inactive member (cannot log in, hidden from
-- progress, prayer and pushes) so the card can read "from Ryan Hendrickson".

insert into public.members (id, phone, display_name, is_admin, is_active)
values ('00000000-0000-4000-8000-0000000000a1', '+10000000001', 'Ryan Hendrickson', false, false)
on conflict (id) do nothing;

insert into public.recipes (id, member_id, title, category, source_url, ingredients, instructions, photo_path, created_at)
values (
  '00000000-0000-4000-8000-0000000000b1',
  '00000000-0000-4000-8000-0000000000a1',
  'Creamy Blueberry Pie',
  'dessert',
  'https://www.allrecipes.com/recipe/12155/creamy-blueberry-pie/',
  E'3 cups fresh blueberries\n1 (9 inch) deep dish pie crust\n\nCustard\n1 cup white sugar\n1/3 cup all-purpose flour\n1/8 teaspoon salt\n2 eggs, beaten\n1/2 cup sour cream\n1 teaspoon vanilla extract\n\nStreusel\n1/2 cup brown sugar\n1/2 cup all-purpose flour\n1/4 cup butter',
  E'Heat the oven to 350°F. Fill the pie shell with the blueberries.\n\nFor the custard, stir together the sugar, flour and salt, then mix in the eggs, sour cream and vanilla until smooth. Pour it evenly over the berries.\n\nFor the streusel, mix the brown sugar and flour in a separate bowl and work in the butter with a pastry blender until it looks like coarse crumbs. Scatter it over the top of the pie.\n\nBake 50 to 55 minutes, until the top is lightly golden. Let it cool on a wire rack before slicing.\n\nServes 8. Enjoy, ladies!',
  '00000000-0000-4000-8000-0000000000a1/creamy-blueberry-pie.jpg',
  '2026-12-01 12:00:00-06'
)
on conflict (id) do nothing;
